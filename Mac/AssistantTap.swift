import AVFoundation
import CoreAudio

enum CaptureEvent {
    case waiting
    case preparing(Int)
    case started
    case binding(TapTarget.OutputBinding)
    case audio([AACFrame], Float, Double, trace: [Float] = [])
    case failed(String)
}

protocol AssistantCapture: AnyObject {
    func start(_ app: AssistantApp, silenceLocal: Bool, report: @escaping (CaptureEvent) -> Void)
    func stopReporting(_ completion: @escaping (Bool) -> Void)
}

// The real-time callback may only copy a bounded amount of tap data. Encode
// serially away from both HAL and the UI. The pool also bounds outstanding
// main-queue deliveries when the Mac is busy.
final class TapPump {
    private let encoder = try? AACEncoder()
    private let queue = DispatchQueue(label: "duplex.tap.encoder", qos: .userInitiated)
    private let lock = NSLock()
    private var pool: [AVAudioPCMBuffer]
    private var live = true
    private var sampler = MonitorGuard.Trace()
    private var pendingTrace: [Float] = []
    private var peakRMS: Float = 0
    private let stride: Int
    private let report: (CaptureEvent) -> Void

    init(format: AVAudioFormat, report: @escaping (CaptureEvent) -> Void) throws {
        let bytes = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard format.commonFormat == .pcmFormatFloat32,
              (8000...192000).contains(format.sampleRate), (1...8).contains(format.channelCount),
              bytes == 4 * (format.isInterleaved ? Int(format.channelCount) : 1) else {
            throw MicError.message("Mac 当前的播放格式不受支持")
        }
        stride = bytes
        self.report = report
        pool = (0..<8).compactMap { _ in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) }
        guard pool.count == 8, encoder != nil else { throw MicError.message("Mac 声音尚未准备好") }
    }

    func cancel() {
        lock.lock(); live = false; lock.unlock()
    }

    private func recycle(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); pool.append(buffer); lock.unlock()
    }

    func submit(_ input: UnsafePointer<AudioBufferList>, stamp: Double) {
        guard lock.try() else { return }
        guard live, let buffer = pool.popLast() else { lock.unlock(); return }
        lock.unlock()
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let dest = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard src.count == dest.count, src.count > 0 else { recycle(buffer); return }
        let bytes = Int(src[0].mDataByteSize)
        guard bytes > 0, bytes.isMultiple(of: stride), bytes / stride <= Int(buffer.frameCapacity) else {
            recycle(buffer); return
        }
        buffer.frameLength = AVAudioFrameCount(bytes / stride)
        for i in 0..<src.count {
            guard Int(src[i].mDataByteSize) == bytes, Int(dest[i].mDataByteSize) >= bytes,
                  src[i].mNumberChannels == dest[i].mNumberChannels,
                  let source = src[i].mData, let destination = dest[i].mData else {
                recycle(buffer); return
            }
            memcpy(destination, source, bytes)
        }
        queue.async { [self] in
            guard isLive, ProcessInfo.processInfo.systemUptime - stamp < 0.20 else { recycle(buffer); return }
            do {
                guard let result = try encoder?.encode(buffer) else { recycle(buffer); return }
                peakRMS = max(peakRMS, result.pcm.rms)
                pendingTrace.append(contentsOf: sampler.reduce(result.pcm.data))
                if pendingTrace.count > 256 { pendingTrace.removeFirst(pendingTrace.count - 256) }
                guard !result.packets.isEmpty else { recycle(buffer); return }
                let trace = pendingTrace
                pendingTrace = []
                let rms = peakRMS
                peakRMS = 0
                let packets = result.packets
                DispatchQueue.main.async { [self] in
                    defer { recycle(buffer) }
                    guard isLive, ProcessInfo.processInfo.systemUptime - stamp < 0.20 else { return }
                    report(.audio(packets, rms, stamp, trace: trace))
                }
            } catch {
                recycle(buffer)
                cancel()
                DispatchQueue.main.async { [report] in report(.failed("Mac 声音处理失败，请重新开始通话。")) }
            }
        }
    }

    private var isLive: Bool {
        lock.lock(); defer { lock.unlock() }
        return live
    }
}

/// One instance per explicit start. Creation, permission prompts, device I/O
/// and teardown are serialized off the main queue so the uplink can continue.
@available(macOS 14.2, *)
final class AssistantTap: AssistantCapture {
    private static let setup = DispatchQueue(label: "duplex.tap.lifecycle", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var target: TapTarget?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var pump: TapPump?
    private let cancellation = NSLock()
    private var stopped = false
    private var startedIO = false
    private var teardownOK = true
    private var lastBinding: TapTarget.OutputBinding?
    private func resolve(_ app: AssistantApp, automatic: Bool, report: @escaping (CaptureEvent) -> Void) throws -> TapTarget? {
        try TapTarget.resolve(app, automatic: automatic) { binding in
            guard lastBinding != binding else { return }
            lastBinding = binding
            DispatchQueue.main.async { report(.binding(binding)) }
        }
    }
    private var cancelled: Bool {
        cancellation.lock(); defer { cancellation.unlock() }
        return stopped
    }

    func start(_ app: AssistantApp, silenceLocal: Bool, report: @escaping (CaptureEvent) -> Void) {
        Self.setup.async { [self] in
            guard !cancelled else { return }
            let started = ProcessInfo.processInfo.systemUptime
            let timer = DispatchSource.makeTimerSource(queue: Self.setup)
            timer.schedule(deadline: .now(), repeating: .milliseconds(silenceLocal ? 250 : 750))
            timer.setEventHandler { [weak self] in
                guard let self, !self.cancelled else { return }
                do {
                    let priorBinding = self.lastBinding
                    let current = try self.resolve(app, automatic: silenceLocal, report: report)
                    if let active = self.target {
                        guard active == current else { throw MicError.message("Mac 的播放设备已改变，请重新开始通话。") }
                        // Verify the private reader again after a device-list
                        // change. Never substitute the virtual UID as a source.
                        if silenceLocal && (active.system != nil || priorBinding != self.lastBinding) {
                            try self.verifyInstalled(active)
                        }
                        return
                    }
                    guard let current else {
                        if ProcessInfo.processInfo.systemUptime - started > 60 {
                            throw MicError.message("未找到助手播放流，请打开语音再试")
                        }
                        DispatchQueue.main.async { report(.waiting) }
                        return
                    }
                    // A system tap lists exclusions, not selected applications.
                    DispatchQueue.main.async { report(.preparing(current.system == nil ? current.objects.count : 0)) }
                    try self.install(current, app: app, silenceLocal: silenceLocal, report: report)
                    guard !self.cancelled else { self.teardown(); return }
                    self.target = current
                    DispatchQueue.main.async { report(.started) }
                } catch {
                    self.teardown()
                    DispatchQueue.main.async { report(.failed(error.localizedDescription)) }
                }
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stopReporting(_ completion: @escaping (Bool) -> Void) {
        cancellation.lock(); stopped = true; cancellation.unlock()
        Self.setup.async { [self] in
            teardown()
            let success = teardownOK
            DispatchQueue.main.async { completion(success) }
        }
    }

    private func teardown() {
        timer?.cancel()
        timer = nil
        pump?.cancel()
        if let proc {
            if startedIO && AudioDeviceStop(aggregate, proc) != noErr { teardownOK = false }
            if AudioDeviceDestroyIOProcID(aggregate, proc) != noErr { teardownOK = false }
        }
        startedIO = false
        proc = nil
        if aggregate != kAudioObjectUnknown && AudioHardwareDestroyAggregateDevice(aggregate) != noErr {
            teardownOK = false
        }
        if tap != kAudioObjectUnknown && AudioHardwareDestroyProcessTap(tap) != noErr { teardownOK = false }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
        target = nil
        pump = nil
    }

    // Distinct and non-interchangeable grants. A narrow tap can never
    // fall back to a system mix. A system mix cannot mirror to local output.
    static func description(for target: TapTarget, silenceLocal: Bool = false) throws -> CATapDescription {
        if let system = target.system {
            guard silenceLocal, target.output == system.main.id, target.uid == system.main.uid,
                  target.objects == system.excluded else { throw MicError.message("通话范围不匹配。") }
            return try SystemAudio.description(system)
        }
        guard !target.objects.isEmpty, !target.objects.contains(kAudioObjectUnknown),
              !target.uid.isEmpty, !target.uid.lowercased().contains("blackhole") else {
            throw MicError.message("缺少所选助手的播放流")
        }
        let description = CATapDescription(processes: target.objects, deviceUID: target.uid, stream: 0)
        description.name = "Remote Audio · 所选助手"
        description.isPrivate = true
        description.isExclusive = false
        // This setting is per included process and output stream. Stopping
        // the private reader restores local playback, including on process exit.
        // Never write a system output, speaker volume or hardware mute property.
        description.muteBehavior = silenceLocal ? .mutedWhenTapped : .unmuted
        if #available(macOS 26.0, *) { description.isProcessRestoreEnabled = false }
        guard !description.isExclusive, description.isPrivate, description.deviceUID == target.uid,
              Set(description.processes) == Set(target.objects), description.stream == 0 else {
            throw MicError.message("无法安全限定助手的输出")
        }
        return description
    }

    static func confirmsIsolation(_ description: CATapDescription, target: TapTarget) -> Bool {
        if let plan = target.system {
            return target.objects == plan.excluded && target.output == plan.main.id && target.uid == plan.main.uid &&
                SystemAudio.confirms(description, for: plan)
        }
        return description.muteBehavior == .mutedWhenTapped && !description.isExclusive &&
            description.isPrivate && !target.objects.isEmpty && description.stream == 0 &&
            description.deviceUID == target.uid && Set(description.processes) == Set(target.objects)
    }

    private func install(_ target: TapTarget, app: AssistantApp, silenceLocal: Bool,
                         report: @escaping (CaptureEvent) -> Void) throws {
        guard (app == .wholeMac) == (target.system != nil) else { throw MicError.message("通话范围发生变化。") }
        let description = try Self.description(for: target, silenceLocal: silenceLocal)
        guard !cancelled else { return }
        try check(AudioHardwareCreateProcessTap(description, &tap))
        let uid = HALProperty.string(tap, kAudioTapPropertyUID)
        var asbd = AudioStreamBasicDescription()
        guard !uid.isEmpty, HALProperty.read(tap, kAudioTapPropertyFormat, &asbd),
              let format = AVAudioFormat(streamDescription: &asbd) else {
            throw MicError.message("无法读取 Mac 播放格式")
        }
        let config: [String: Any] = [
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceNameKey: "Remote Audio · 通话声音",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: true]]
        ]
        guard !cancelled else { return }
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate))
        let pump = try TapPump(format: format, report: report)
        self.pump = pump
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, _, _ in
            pump.submit(input, stamp: ProcessInfo.processInfo.systemUptime)
        })
        guard !cancelled else { return }
        guard let proc, try resolve(app, automatic: silenceLocal, report: report) == target else {
            throw MicError.message("播放设备已改变，请重试。")
        }
        try check(AudioDeviceStart(aggregate, proc))
        startedIO = true
        if silenceLocal { try verifyInstalled(target) }
    }

    private func verifyInstalled(_ target: TapTarget) throws {
        // Check what HAL actually installed, including the device and stream.
        var current: Unmanaged<CATapDescription>?
        guard HALProperty.read(tap, kAudioTapPropertyDescription, &current),
              let actual = current?.takeRetainedValue(), Self.confirmsIsolation(actual, target: target) else {
            throw MicError.message("无法确认声音只在远端播放，已停止通话。")
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw MicError.message("请检查系统设置里的音频录制权限，再重新开始通话。（\(status)）")
        }
    }
}
