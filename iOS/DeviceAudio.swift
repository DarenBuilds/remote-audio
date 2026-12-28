import AVFoundation
import CryptoKit

// Only non-identifying port types go into diagnostics. Port identifiers are
// retained in memory during a call to detect a swap between similar headsets.
struct CallRoute: Equatable {
    let inputs: [AVAudioSession.Port]
    let outputs: [AVAudioSession.Port]
    private let identity: [String]

    init(_ inputs: [AVAudioSession.Port], _ outputs: [AVAudioSession.Port], identity: [String] = []) {
        self.inputs = inputs
        self.outputs = outputs
        self.identity = identity.sorted()
    }

    init(_ value: AVAudioSessionRouteDescription) {
        self.init(value.inputs.map(\.portType), value.outputs.map(\.portType),
                  identity: value.inputs.map { "in:" + $0.uid } + value.outputs.map { "out:" + $0.uid })
    }

    var ports: [String] {
        inputs.map { "in:" + $0.rawValue } + outputs.map { "out:" + $0.rawValue }
    }
    var complete: Bool { !inputs.isEmpty && !outputs.isEmpty }
    var builtIn: Bool { inputs == [.builtInMic] && outputs == [.builtInSpeaker] }
    var headphoneOutput: Bool {
        guard outputs.count == 1, let output = outputs.first, complete else { return false }
        return [AVAudioSession.Port.headphones, .bluetoothHFP, .bluetoothLE, .bluetoothA2DP].contains(output)
    }
    var bluetooth: Bool {
        guard outputs.count == 1, let output = outputs.first else { return false }
        return [AVAudioSession.Port.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains(output)
    }
    var identifiedBluetooth: Bool {
        bluetooth && inputs.count == 1 && identity.count == 2 &&
            identity.contains { $0.hasPrefix("in:") && $0.count > 3 } &&
            identity.contains { $0.hasPrefix("out:") && $0.count > 4 }
    }
    func temporaryBluetoothChange(to other: CallRoute) -> Bool {
        guard identifiedBluetooth else { return false }
        if other.outputs.isEmpty { return true }
        guard other.bluetooth else { return false }
        // A profile switch is only a reason to wait silently. It is never
        // proof of identity, even if the headset's display name is identical.
        return outputs != other.outputs || other.inputs.isEmpty
    }
    var outputType: ReplyOutput {
        switch outputs.first {
        case .bluetoothHFP: return .hfp
        case .bluetoothA2DP: return .media
        case .bluetoothLE: return .lowEnergy
        case .headphones: return .wired
        case .usbAudio: return .usb
        default: return .other
        }
    }
    var outputLabel: String { builtIn ? "内置扬声器" : outputType.label }
    // Recognize the identical Bluetooth output without storing its name or UID.
    // Wired headphone jacks do not identify the headphones plugged into them.
    var gainPreference: String? {
        guard headphoneOutput, outputs.first != .headphones,
              let item = identity.first(where: { $0.hasPrefix("out:") && $0.count > 4 }) else { return nil }
        let digest = SHA256.hash(data: Data((outputLabel + item).utf8))
        return "voicebridge.reply." + Data(digest).base64EncodedString()
    }
    var internalOrMissing: Bool {
        (inputs.isEmpty || inputs == [.builtInMic]) && (outputs.isEmpty || outputs == [.builtInSpeaker])
    }
    func sameDevice(as other: CallRoute) -> Bool {
        (builtIn && other.builtIn) || self == other
    }
}

enum AudioPlan: String {
    case engine, voiceUnit, microphone
}

protocol PhoneAudio: AnyObject {
    var playbackMode: PlaybackMode { get }
    var voiceProcessing: Bool { get }
    var running: Bool { get }
    var route: CallRoute { get }
    var configurationChanged: (() -> Void)? { get set }
    var details: [String: Any] { get }
    func requestPermission(_ completion: @escaping (Bool) -> Void)
    func start(plan: AudioPlan, output: HeadphoneBuffer, input: @escaping (AVAudioPCMBuffer) -> Void) throws
    func reactivate() throws
    func discardGraph()
    func stop()
}

extension PhoneAudio {
    func reactivate() throws {}
}

// Accept only the engine being watched. Deliver asynchronously: hardware
// notifications can arrive on the engine's own queue while a graph is being
// assembled. Deallocating or stopping the graph there can deadlock.
final class GraphNotifications {
    private var token: NSObjectProtocol?
    private var generation = 0

    func watch(_ engine: AVAudioEngine, changed: @escaping () -> Void) {
        clear()
        let current = generation
        token = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                        object: engine, queue: nil) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current else { return }
                changed()
            }
        }
    }

    func clear() {
        generation &+= 1
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
    }

    deinit { clear() }
}

final class DeviceAudio: PhoneAudio {
    private let session = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var player: AVAudioSourceNode?
    private var voiceUnit: CallVoiceUnit?
    private let notifications = GraphNotifications()
    private var configured = false
    private var graphStage = "idle"
    private var requestedProcessing = false
    private var inputRate: Double = 0
    private var inputChannels: UInt32 = 0
    private var preferenceFailures: [Int] = []
    var configurationChanged: (() -> Void)?
    var running: Bool { voiceUnit?.running ?? (engine?.isRunning == true) }
    var route: CallRoute { CallRoute(session.currentRoute) }

    var details: [String: Any] {
        var result: [String: Any] = [
            "stage": graphStage, "sample_rate": session.sampleRate,
            "system_output_volume": session.outputVolume, "other_audio": session.isOtherAudioPlaying,
            "output_latency_ms": session.outputLatency * 1000, "input_latency_ms": session.inputLatency * 1000,
            "io_ms": session.ioBufferDuration * 1000, "input_hz": inputRate,
            "input_channels": inputChannels, "hw_input_channels": session.inputNumberOfChannels,
            "hw_output_channels": session.outputNumberOfChannels, "microphone_available": session.isInputAvailable,
            "mode": session.mode.rawValue, "category": session.category.rawValue,
            "pref_errors": preferenceFailures, "processing_requested": requestedProcessing,
            "playback_node": player != nil || voiceUnit != nil
        ]
        if let engine, requestedProcessing {
            result["input_processing"] = engine.inputNode.isVoiceProcessingEnabled
            result["output_processing"] = engine.outputNode.isVoiceProcessingEnabled
            result["bypassed"] = engine.inputNode.isVoiceProcessingBypassed
        }
        if let voiceUnit { result["unit_processing"] = voiceUnit.processing }
        return result
    }

    // Do not force a loudspeaker override: an iPad has no telephone earpiece,
    // and users who already connected a headset must retain that route.
    static func mode(inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port],
                     processing: Bool, playerReady: Bool) -> PlaybackMode {
        guard outputs.count == 1, !inputs.isEmpty, let output = outputs.first else { return .unsupported }
        switch output {
        case .builtInSpeaker:
            guard inputs == [.builtInMic] else { return .unsupported }
            guard processing else { return .protectionUnavailable }
            return playerReady ? .speaker : .failed
        case .headphones, .bluetoothHFP, .bluetoothLE, .bluetoothA2DP, .usbAudio:
            return playerReady ? .headphones : .failed
        default: return .unsupported
        }
    }

    var voiceProcessing: Bool {
        if let voiceUnit { return voiceUnit.running && voiceUnit.processing }
        guard requestedProcessing, let engine, engine.isRunning else { return false }
        return engine.inputNode.isVoiceProcessingEnabled && engine.outputNode.isVoiceProcessingEnabled &&
            !engine.inputNode.isVoiceProcessingBypassed
    }

    var playbackMode: PlaybackMode {
        let ports = route
        return Self.mode(inputs: ports.inputs, outputs: ports.outputs,
                         processing: voiceProcessing, playerReady: (player != nil || voiceUnit != nil) && running)
    }

    func requestPermission(_ completion: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission(completionHandler: completion)
    }

    func start(plan: AudioPlan, output: HeadphoneBuffer, input onInput: @escaping (AVAudioPCMBuffer) -> Void) throws {
        precondition(engine == nil && voiceUnit == nil)
        inputRate = 0
        inputChannels = 0
        requestedProcessing = plan != .microphone
        // A configuration change can stop the I/O unit without removing the
        // device. Keep the session active across repairs. Reapplying hardware
        // preferences during a live change can provoke another reconfiguration.
        if !configured {
            graphStage = "category"
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.mixWithOthers, .allowBluetoothHFP])
            preferenceFailures = []
            for request in [{ try self.session.setPreferredSampleRate(48000) },
                            { try self.session.setPreferredIOBufferDuration(0.020) },
                            { try self.session.setPrefersInterruptionOnRouteDisconnect(true) }] {
                do { try request() } catch { preferenceFailures.append((error as NSError).code) }
            }
        }
        graphStage = "activate"
        try session.setActive(true)
        configured = true
        if plan == .voiceUnit {
            let ports = route
            guard Self.mode(inputs: ports.inputs, outputs: ports.outputs, processing: true,
                            playerReady: true).permitsAudio else { throw MicError.message("当前设备不能双向通话") }
            graphStage = "voice_unit"
            let io = try CallVoiceUnit(output: output, input: onInput)
            voiceUnit = io
            inputRate = 48000
            inputChannels = 1
            try io.start()
            guard ports.sameDevice(as: route) else { throw MicError.message("设备已变化") }
        } else {
            try buildEngine(output: plan == .engine ? output : nil, processing: requestedProcessing, input: onInput)
        }
        graphStage = "started"
    }

    private func buildEngine(output: HeadphoneBuffer?, processing: Bool,
                             input onInput: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let engine = AVAudioEngine()
        engine.isAutoShutdownEnabled = false
        let input = engine.inputNode
        if processing {
            graphStage = "voice_processing"
            try input.setVoiceProcessingEnabled(true)
            input.isVoiceProcessingBypassed = false
            guard input.isVoiceProcessingEnabled && engine.outputNode.isVoiceProcessingEnabled &&
                    !input.isVoiceProcessingBypassed else { throw MicError.message("系统回声消除未就绪") }
        }
        graphStage = "connect"
        // Building the voice-processing I/O nodes can change the negotiated
        // route and format. Inspect the route afterwards, not before the build.
        let ports = route
        if let output, Self.mode(inputs: ports.inputs, outputs: ports.outputs,
                                 processing: processing, playerReady: true).permitsAudio {
            let source = output.node()
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: HeadphoneBuffer.format)
            player = source
        }
        graphStage = "input_format"
        let format = input.outputFormat(forBus: 0)
        inputRate = format.sampleRate
        inputChannels = format.channelCount
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32 else {
            throw MicError.message("麦克风格式不可用")
        }
        // nil follows the actual format. PCMEncoder adapts each delivered
        // buffer to 48 kHz. Never force a stale, pre-negotiation tap format.
        input.installTap(onBus: 0, bufferSize: 960, format: nil) { buffer, _ in onInput(buffer) }
        self.engine = engine
        notifications.watch(engine) { [weak self] in self?.configurationChanged?() }
        graphStage = "prepare"
        engine.prepare()
        graphStage = "engine_start"
        try engine.start()
    }

    // Reactivation alone creates no input tap or player. Recheck the
    // system-selected route before rebuilding any recording graph.
    func reactivate() throws {
        graphStage = "reactivate"
        try session.setActive(true)
    }

    func discardGraph() {
        notifications.clear()
        voiceUnit?.stop()
        voiceUnit = nil
        let old = engine
        engine = nil
        old?.stop()
        old?.inputNode.removeTap(onBus: 0)
        player = nil
    }

    func stop() {
        discardGraph()
        configured = false
        graphStage = "idle"
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// Only the input tap calls submit(). Bind an encoder to a single authenticated
// connection and reset it on mute/reconnect, including any delayed AAC samples.
final class MicUplink {
    private let lock = NSLock()
    private var token = 0
    private var enabled = false
    private var pending = 0
    private var count = 0
    private var lastInput: Double?
    private var lastFrames: UInt32 = 0
    private var lastRate: Double = 0
    var activity: (count: Int, last: Double?, frames: UInt32, rate: Double) {
        lock.lock()
        defer { lock.unlock() }
        return (count, lastInput, lastFrames, lastRate)
    }
    private var encoder: AACEncoder?
    private var encoderToken = -1
    private let reference: SpeakerReference
    init(reference: SpeakerReference) { self.reference = reference }
    var onAudio: ((Float, [AACFrame], Double) -> Void)?
    var onFailure: (() -> Void)?

    func setEnabled(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        if enabled != value { token += 1; enabled = value }
    }

    func submit(_ buffer: AVAudioPCMBuffer) {
        let stamp = ProcessInfo.processInfo.systemUptime
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0,
              buffer.format.commonFormat == .pcmFormatFloat32, lock.try() else { return }
        count += 1
        lastInput = stamp
        lastFrames = buffer.frameLength
        lastRate = buffer.format.sampleRate
        guard enabled && pending < 3 else { lock.unlock(); return }
        let current = token
        pending += 1
        lock.unlock()
        do {
            if encoderToken != current { encoder = try AACEncoder(); encoderToken = current }
            let result = try encoder?.encode(buffer, speaker: reference)
            let packets = result?.packets ?? []
            let level = result?.pcm.rms ?? 0
            DispatchQueue.main.async { [weak self] in
                guard let self, self.complete(current), ProcessInfo.processInfo.systemUptime - stamp < 0.25 else { return }
                self.onAudio?(level, packets, stamp)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.complete(current) else { return }
                self.onFailure?()
            }
        }
    }

    private func complete(_ current: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending -= 1
        return enabled && current == token
    }
}
