import Foundation
import Network
import CoreAudio
import Combine

protocol MicSink: AnyObject {
    var level: ((Float) -> Void)? { get set }
    var receivedSamples: Int { get }
    var droppedPackets: Int { get }
    var renderedSamples: Int { get }
    func start(device: OutputDevice) throws
    func write(_ pcm: Data)
    func flush()
    func stop()
}

extension AudioOutput: MicSink {}

final class Receiver: ObservableObject {
    @Published var status = "未启动"
    @Published var phone = "等待 iPad"
    @Published var active = false
    @Published var connected = false
    @Published var meter: Float = 0
    @Published var devices: [OutputDevice] = []
    @Published var selected: UInt32 = 0
    @Published private(set) var pairing: Pairing?
    @Published private(set) var pairingBusy = false
    @Published private(set) var pairingFailure: PairingFailure?
    @Published private(set) var pairingCode: URL?
    private let vault: PairingVault?
    private var verifiedIndependent: String?
    private let pairingAddresses: () -> [String]
    @Published private(set) var slot: PairSlot
    @Published private(set) var systemPaused = false
    weak var oneTouch: OneTouch?
    private(set) var callID: UUID?
    private(set) var terminalSupported = false
    private(set) var terminalRequested = false
    private var lastTerminal: TerminalState?
    private var recentSignal: Double?
    private var lastTerminalResult = ""
    @Published private(set) var callFailure: TerminalState?
    private var stoppedCalls: [UUID: Double] = [:]
    // A lost STOP datagram must not allow a stale retry of a stopped
    // recording session to regain the Mac. Allow a genuinely new call ID.
    private func rememberStop() {
        guard let id = callID, oneTouch?.systemWide == true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        stoppedCalls = stoppedCalls.filter { $0.value > now }
        if stoppedCalls.count >= 32, let first = stoppedCalls.min(by: { $0.value < $1.value })?.key {
            stoppedCalls.removeValue(forKey: first)
        }
        stoppedCalls[id] = now + 90
    }

    func stopCall() {
        guard connected, let current = wire else { return }
        release(explicit: true)
        current.finish(listenerSide: true)
        status = "通话已停止"
    }
    var displayStatus: String {
        guard connected, let oneTouch, oneTouch.managesTerminal else { return status }
        return oneTouch.terminal.ready ? "远端通话中" : oneTouch.terminal.label
    }

    func publishTerminal(force: Bool = false) {
        guard terminalSupported, connected, let wire else { return }
        let state = oneTouch?.managesTerminal == true ? oneTouch?.terminal ?? .preparing : .manual
        guard force || lastTerminal != state else { return }
        lastTerminal = state
        wire.send(AudioKind.terminal, state.packet)
    }

    // End only this call. Keep the authorized listener waiting and repeat the
    // same idempotent stop code on this same DTLS association.
    func endTerminal(_ reason: TerminalState) {
        guard reason.failed, connected, terminalSupported, let current = wire else { return }
        lastTerminalResult = String(describing: reason)
        callFailure = reason
        release(explicit: true)
        current.finish(failure: reason)
        status = reason.label
    }
    private var lastUserStop = false
    private var firstRender = 0
    private var livePackets = 0
    private var sawSignal = false
    private var lastRendered = 0
    private var renderProgress = 0.0
    private var acceptedAt = 0.0

    var hasLiveAudio: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard active, connected, callID != nil, !muted, !systemPaused,
              let lastUplink, now - lastUplink < 1.5, livePackets >= 2, sawSignal,
              output.renderedSamples > firstRender, now - renderProgress < 1.5 else { return false }
        return true
    }

    private func resetAudioProof() {
        firstRender = output.renderedSamples
        lastRendered = firstRender
        livePackets = 0
        sawSignal = false
        recentSignal = nil
        renderProgress = 0
        lastUplink = nil
    }
    @Published var muted = false {
        didSet {
            resetAudioProof()
            output.flush()
            wire?.send(6, Data([muted ? 1 : 0]))
        }
    }
    let assistant: ReturnController
    private let output: MicSink
    private let deviceList: () -> [OutputDevice]
    private let makeListener: (Pairing) throws -> NWListener
    private let allowPeer: (NWEndpoint) -> Bool
    private var listener: NWListener?
    private var wire: Wire?
    private var candidates: [ObjectIdentifier: Wire] = [:]
    #if DUPLEX_TESTS
    var pendingHandshakeCount: Int { candidates.count }
    #endif
    private var decoder: AACDecoder?
    private var senderAnchor = 0.0
    private var receiverAnchor = 0.0
    private var audioFrames = 0
    private var lastAge: Double = 0
    private var diagnosticTimer: Timer?
    private var lastIdleStatus: String?
    private var afterCallUntil = 0.0
    private var inputSession = UUID()
    private var connectionCount = 0
    private var lastUplink: Double?

    func inputState(blackHole: AudioDeviceID?) -> RemoteInput {
        guard active else { return .stopped }
        guard connected else { return .waiting }
        guard selected == blackHole else { return .wrongDevice }
        guard !muted else { return .muted }
        guard let lastUplink else { return .connected }
        return ProcessInfo.processInfo.systemUptime - lastUplink < 1.5 ? .sending(inputSession) : .stalled
    }

    init(pairing: Pairing? = nil, output: MicSink = AudioOutput(),
         assistant: ReturnController = ReturnController(), deviceList: @escaping () -> [OutputDevice] = loopbackDevices,
         makeListener: @escaping (Pairing) throws -> NWListener = DuplexAddress.privateListener,
         allowPeer: @escaping (NWEndpoint) -> Bool = DuplexAddress.isPrivatePeer, diagnostics: Bool = true,
         slot: PairSlot = .tablet, vault: PairingVault? = nil,
         pairingAddresses: @escaping () -> [String] = DuplexAddress.localAddresses) {
        self.vault = vault
        self.pairingAddresses = pairingAddresses
        self.slot = slot
        self.pairing = pairing
        self.phone = "等待 " + slot.label
        self.output = output
        self.assistant = assistant
        self.deviceList = deviceList
        self.makeListener = makeListener
        self.allowPeer = allowPeer
        refresh()
        output.level = { [weak self] in self?.meter = $0 }
        guard diagnostics else { return }
        diagnosticTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.active || self.lastIdleStatus != self.status ||
                ProcessInfo.processInfo.systemUptime < self.afterCallUntil else { return }
            self.lastIdleStatus = self.active ? nil : self.status
            let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(PairStore.namespace + "/diagnostics.json")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var info: [String: Any] = [
                "status": self.status, "connected": self.connected, "audio_frames": self.audioFrames,
                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "test",
                "connections": self.connectionCount, "audio_confirmed": self.hasLiveAudio,
                "system_paused": self.systemPaused, "one_touch": self.oneTouch?.enabled ?? false,
                "input_owned": self.oneTouch?.ownsInput ?? false, "slot": self.slot.label,
                "last_packet_age": self.lastAge, "output_samples": self.output.receivedSamples,
                "output_drops": self.output.droppedPackets, "rendered_samples": self.output.renderedSamples,
                "meter": self.meter, "time": Date().timeIntervalSince1970,
                "terminal_negotiated": self.terminalSupported, "duplex_requested": self.terminalRequested,
                "terminal_state": String(describing: self.lastTerminal ?? .manual),
                "terminal_last_failure": self.lastTerminalResult,
                "system_scope_authorized": self.oneTouch?.systemWide == true && self.oneTouch?.enabled == true,
                "system_output_active": self.assistant.localPlaybackSuppressed && self.assistant.selected == .wholeMac &&
                    self.assistant.outputBinding == .systemMix,
                "system_remote_playback_ready": self.assistant.systemReady,
                "assistant_input": self.oneTouch?.observedInput.rawValue ?? "unknown",
                "assistant_local_suppressed": self.assistant.localPlaybackSuppressed,
                "assistant_output_binding": self.assistant.outputBinding?.rawValue ?? "none",
                "assistant_shared_input_seen": self.assistant.bridgeInputObserved,
                "remote_playout_confirmed": self.assistant.replyConfirmed,
                "recent_input_signal": self.recentSignal.map { ProcessInfo.processInfo.systemUptime - $0 < 1.5 } ?? false,
                "return_enabled": self.assistant.armed, "return_frames": self.assistant.frameCount,
                "return_meter": self.assistant.level,
                "return_status": self.assistant.status, "return_requested": self.assistant.available,
                "return_processes": self.assistant.matchedProcesses, "tap_started": self.assistant.captureStarted
            ]
            info["assistant_local_release_confirmed"] = self.assistant.playbackReleased
            if let output = self.output as? AudioOutput { info["trimmed_samples"] = output.trimmedSamples }
            if let link = self.assistant.link {
                let report = link.report
                info["ipad"] = [
                    "probe": report.probe, "mode": report.mode.label, "voice_processing": report.voiceProcessing,
                    "network_rtt_ms": link.roundTripMS, "playout_queue_ms": report.queueFrames / 48,
                    "decoded": report.decoded, "rendered_samples": report.rendered, "dropped": report.dropped,
                    "overflows": report.overflows, "underruns": report.underruns, "echo_blocks": report.residualBlocks,
                    "audible_renders": report.audibleRenders,
                    "input_ready": report.readiness == .ready, "audio_repairs": report.repairs ?? 0,
                    "route_type": report.output?.label ?? report.mode.label, "gain_db": report.gainDB ?? 0
                ] as [String: Any]
            }
            if let wire = self.wire { info["wire"] = wire.snapshot }
            try? JSONSerialization.data(withJSONObject: info, options: .sortedKeys).write(to: url, options: .atomic)
        }
    }

    deinit { diagnosticTimer?.invalidate() }

    func refresh() {
        devices = deviceList()
        if !devices.contains(where: { $0.id == selected }) { selected = devices.first?.id ?? 0 }
    }

    func start() {
        guard !active, !pairingBusy else { return }
        guard let pairing else { status = pairingFailure?.localizedDescription ?? "请先恢复原配对或在右上角配对"; return }
        hidePairingCode()
        refresh()
        guard selected != 0 else { status = "Mac 的通话组件不可用，请检查安装。"; return }
        do {
            let listener = try makeListener(pairing)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready: self.status = "等待连接"
                case .failed: self.stop(); self.status = "接收服务启动失败，请检查 Tailscale"
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener, self.allowPeer(connection.endpoint) else {
                    connection.cancel(); return
                }
                self.accept(connection)
            }
            self.listener = listener
            active = true
            status = "准备连接"
            listener.start(queue: .main)
        } catch { status = error.localizedDescription }
    }

    private func accept(_ connection: NWConnection) {
        guard candidates.count < 4 else { connection.cancel(); return }
        let wire = Wire(connection)
        let identifier = ObjectIdentifier(wire)
        candidates[identifier] = wire
        wire.onFrame = { [weak self, weak wire] kind, payload in
            guard let self, let wire else { return }
            if kind == 1 {
                guard self.wire !== wire, self.active,
                      let hello = try? JSONDecoder().decode(Hello.self, from: payload),
                      hello.version == 4, hello.sentUptime.isFinite, hello.sentUptime >= 0,
                      hello.sampleRate == 48000, hello.channels == 1, hello.format == "aac-lc",
                      let device = self.deviceList().first(where: { $0.id == self.selected }) else {
                    wire.close("音频格式不匹配"); return
                }
                if let id = hello.duplex?.session, let expiry = self.stoppedCalls[id],
                   ProcessInfo.processInfo.systemUptime < expiry {
                    self.candidates.removeValue(forKey: identifier)
                    wire.finish(listenerSide: true)
                    return
                }
                // A second authenticated client must never take over. The same
                // user-generated call UUID may replace its stale transport only.
                if let previous = self.wire {
                    let quiet = ProcessInfo.processInfo.systemUptime - (self.lastUplink ?? self.acceptedAt)
                    guard let call = self.callID, hello.duplex?.session == call, quiet >= 0.70 else {
                        self.candidates.removeValue(forKey: identifier)
                        wire.finish(busy: true)
                        return
                    }
                    self.release(explicit: false)
                    previous.finish(listenerSide: true)
                }
                self.candidates.removeValue(forKey: identifier)
                self.wire = wire
                self.senderAnchor = hello.sentUptime
                self.receiverAnchor = ProcessInfo.processInfo.systemUptime
                do { self.decoder = try AACDecoder(); try self.output.start(device: device) }
                catch { wire.close(error.localizedDescription); return }
                self.inputSession = UUID()
                self.connectionCount += 1
                self.resetAudioProof()
                self.lastUserStop = false
                self.acceptedAt = ProcessInfo.processInfo.systemUptime
                self.callID = hello.duplex?.version == 1 ? hello.duplex?.session : nil
                let callState = hello.duplex?.version == 1 && hello.duplex?.stateVersion == 1
                self.terminalSupported = callState && hello.duplex?.feedbackVersion == 1 &&
                    hello.duplex?.terminalVersion == 1 && hello.duplex?.wantsDuplex != nil
                self.terminalRequested = self.terminalSupported && hello.duplex?.wantsDuplex == true
                self.lastTerminal = nil
                self.lastTerminalResult = ""
                self.callFailure = nil
                self.systemPaused = false
                self.connected = true
                self.phone = String(hello.name.prefix(80))
                self.status = "已连接"
                wire.send(6, Data([self.muted ? 1 : 0]))
                let sender = ReturnSender(offer: hello.duplex) { [weak wire] kind, data in wire?.send(kind, data) }
                self.assistant.connected(sender)
                self.oneTouch?.accepted(self.callID)
                self.publishTerminal()
                if callState { wire.send(AudioKind.callState, Data([1, 0, self.oneTouch?.advice ?? (self.assistant.armed ? 2 : 0)])) }
                wire.onHeartbeat = { [weak self, weak wire] in
                    guard let self, self.wire === wire else { return }
                    self.assistant.heartbeat()
                    self.publishTerminal(force: true)
                    if callState { wire?.send(AudioKind.callState, Data([1, 0, self.oneTouch?.advice ?? (self.assistant.armed ? 2 : 0)])) }
                }
                // Listen messages are accepted only on this active connection.
                wire.onFrame = { [weak self, weak wire, weak sender] kind, payload in
                    guard let self, let wire, self.wire === wire, self.connected else { return }
                    switch kind {
                    case AudioKind.uplink:
                        if !self.systemPaused { self.receiveAudio(payload, from: wire) }
                    case AudioKind.callState:
                        guard callState, payload.count == 2, payload.first == 1, let state = payload.last,
                              (1...3).contains(state) else { return }
                        if state != 2 {
                            if !self.systemPaused {
                                self.systemPaused = true
                                self.resetAudioProof()
                                self.output.flush()
                                self.meter = 0
                                self.oneTouch?.pause()
                            }
                            self.status = state == 1 ? "设备音频暂时被占用" : "正在恢复音频"
                        } else if self.systemPaused {
                            self.systemPaused = false
                            self.resetAudioProof()
                            self.status = "已连接"
                        }
                    case AudioKind.terminal:
                        // Different length from Mac -> phone. This is an
                        // intent only. The playback lease is still mandatory.
                        guard self.terminalSupported, payload.count == 3, payload.prefix(2) == Data([1, 0]),
                              let flag = payload.last, flag <= 1 else { return }
                        let requested = flag == 1
                        if requested != self.terminalRequested {
                            self.terminalRequested = requested
                            self.oneTouch?.intentChanged()
                            self.publishTerminal(force: true)
                        }
                    case AudioKind.listen: sender?.receiveListen(payload)
                    case AudioKind.playbackReport: sender?.receiveReport(payload)
                    case 3:
                        self.lastUserStop = true
                        wire.remoteEnded(self.slot.label + " 已停止", listenerSide: true)
                    default: break  // Never decode a reflected return packet as microphone input.
                    }
                }
            } else { wire.close("需要先确认音频格式") }
        }
        wire.onClose = { [weak self, weak wire] reason in
            guard let self, let wire else { return }
            self.candidates.removeValue(forKey: identifier)
            guard self.wire === wire else { return }
            self.release(explicit: self.lastUserStop)
            self.status = reason
        }
        wire.start()
    }

    private func receiveAudio(_ payload: Data, from wire: Wire) {
        guard let audio = TimedAAC(payload), let decoder else { wire.close("无效音频帧"); return }
        // Compare monotonic deltas. The two devices don't share a wall clock.
        let age = (ProcessInfo.processInfo.systemUptime - receiverAnchor) - (audio.uptime - senderAnchor)
        audioFrames += 1
        lastAge = age.isFinite ? age : -9999
        guard age >= -5, age < 0.5 else { output.flush(); return }
        do {
            let pcm = try decoder.decode(packet: audio.frame.packet, cookie: audio.frame.cookie)
            if !muted && !pcm.isEmpty {
                let now = ProcessInfo.processInfo.systemUptime
                if let lastUplink, now - lastUplink > 1.5 { resetAudioProof() }
                output.write(pcm)
                livePackets = min(livePackets + 1, 2)
                if recentSignal == nil || now - (recentSignal ?? 0) >= 0.20 {
                    let signal = pcm.withUnsafeBytes { data in
                        for i in stride(from: 0, to: data.count - 1, by: 2) {
                            let v = data.loadUnaligned(fromByteOffset: i, as: Int16.self).littleEndian
                            if abs(Int(v)) >= 4 { return true }
                        }
                        return false
                    }
                    if signal {
                        sawSignal = true
                        recentSignal = now
                    }
                }
                let rendered = output.renderedSamples
                if rendered != lastRendered { lastRendered = rendered; renderProgress = now }
                assistant.noteMicrophone(pcm, at: now)
                lastUplink = now
                status = "传送中"
            }
        } catch { wire.close(error.localizedDescription) }
    }

    private func release(explicit: Bool) {
        if explicit { rememberStop() }
        if connected { afterCallUntil = ProcessInfo.processInfo.systemUptime + 7 }
        oneTouch?.lost(explicit: explicit)
        assistant.disconnected(explicit: explicit)
        output.stop()
        meter = 0
        systemPaused = false
        callID = nil
        terminalSupported = false
        terminalRequested = false
        lastTerminal = nil
        resetAudioProof()
        decoder = nil
        lastUplink = nil
        wire = nil
        connected = false
        phone = "等待 " + slot.label
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let pending = Array(candidates.values)
        candidates.removeAll()
        for candidate in pending { candidate.close() }
        let current = wire
        release(explicit: true)
        current?.finish()
        active = false
        status = "已停止"
    }

    var canChangePair: Bool {
        !active && !connected && !pairingBusy && oneTouch?.ownsInput != true && oneTouch?.pending != true
    }
    var isIndependent: Bool { vault?.independent(slot.rawValue) == true }
    var canResetSelection: Bool {
        isIndependent || vault?.needsReselection(slot.rawValue) == true || pairingFailure?.stage == .decode
    }
    var hasUnverifiedPair: Bool { vault?.hasPending(slot.rawValue) == true }
    var mainAction: String {
        if pairingBusy { return "正在核对配对…" }
        if active { return "停止通话" }
        if pairing != nil { return "开始通话" }
        if pairingFailure != nil { return "重试恢复配对" }
        return isIndependent ? "恢复独立配对" : "恢复原配对"
    }
    var suggestedHost: String {
        if let host = pairing?.host { return host }
        let values = pairingAddresses()
        return values.count == 1 ? values[0] : ""
    }

    func mainButton() {
        guard !pairingBusy else { return }
        if pairing == nil { recoverPairing() }
        else if connected, let oneTouch, oneTouch.systemWide { oneTouch.endCurrentCall() }
        else if let oneTouch { oneTouch.listen(!active) }
        else if active { stop() }
        else { start() }
    }

    func selectSlot(_ value: PairSlot, load: ((String) -> Pairing?)? = nil) {
        guard canChangePair, slot != value else { return }
        hidePairingCode()
        slot = value
        verifiedIndependent = nil
        pairing = load?(value.rawValue)
        pairingFailure = nil
        phone = "等待 " + value.label
        status = pairing == nil ? "请恢复或新建配对" : "已配对"
        oneTouch?.changedSlot()
        if load == nil { resumeConfirmedPairing() }
    }

    // Startup can only select a record which this release has already
    // verified after user consent. No automatic retry loop or fallback.
    func resumeConfirmedPairing() {
        guard pairing == nil, pairingFailure == nil, vault?.shouldResume(slot.rawValue) == true else { return }
        recoverPairing()
    }

    func recoverPairing(original: Bool = false) {
        request(original ? .original : .current)
    }

    func verifyNewPairing() {
        guard hasUnverifiedPair else { return }
        request(.verify)
    }

    func dismissPending() {
        guard canChangePair else { return }
        do { try vault?.dismissPending(slot.rawValue) }
        catch { status = error.localizedDescription; return }
        pairingFailure = nil
        status = "已放弃验证，原配对未变"
    }

    func createIndependentPairing(_ host: String) {
        guard canChangePair, !hasUnverifiedPair else { return }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pairingAddresses().contains(address), DuplexAddress.isTailnet(address) else {
            status = "请输入本机 Tailscale IPv4 地址"
            return
        }
        do {
            var created = try Pairing.fresh(host: address, name: Host.current().localizedName ?? "Mac")
            created.port = DuplexAddress.port
            request(.create(created))
        } catch { status = "生成独立配对失败" }
    }

    private func request(_ action: PairingVault.Action) {
        guard canChangePair, let vault else { return }
        let requested = slot
        let restoringIndependent = isIndependent
        pairingBusy = true
        pairingFailure = nil
        hidePairingCode()
        status = "正在核对配对，请留意系统提示"
        vault.execute(action, account: requested.rawValue) { [weak self] result in
            guard let self, self.slot == requested else { return }
            self.pairingBusy = false
            switch result {
            case .failure(let problem):
                self.pairingFailure = problem
                self.status = problem.localizedDescription
            case .success(let restored):
                self.pairing = restored
                switch action {
                case .current:
                    self.verifiedIndependent = restoringIndependent ? restored.acknowledgement : nil
                    self.status = self.isIndependent ? "已恢复独立配对" : "已恢复原配对"
                case .original:
                    self.verifiedIndependent = nil
                    self.status = "已恢复原配对"
                case .create, .verify:
                    self.verifiedIndependent = restored.acknowledgement
                    self.status = "独立配对已验证，请用新版扫码"
                    self.showIndependentCode()
                }
                // Re-evaluate saved authorization against the exact recovered
                // credential. A fresh credential cannot inherit an old grant.
                self.oneTouch?.changedSlot()
            }
        }
    }

    func hidePairingCode() { pairingCode = nil }

    func showIndependentCode() {
        guard canChangePair, isIndependent, let pairing, verifiedIndependent == pairing.acknowledgement else { return }
        pairingCode = pairing.independentURL
    }

    func updateHost(_ host: String) {
        guard canChangePair, let vault, var current = pairing else { return }
        let ip = host.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try vault.correctAddress(ip, for: current, account: slot.rawValue)
            current.host = ip
            pairing = current
            hidePairingCode()
            status = "地址已确认，配对密钥未改动"
        } catch { status = error.localizedDescription }
    }
}
