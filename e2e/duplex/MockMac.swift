import AVFoundation
import Network
import Combine

/// Use the same queue and render function normally driven by AUHAL. No device
/// is opened. Inspect only the rendered test signal, never write a recording.
final class OfflineMicSink: MicSink {
    let output = AudioOutput()
    var level: ((Float) -> Void)? { didSet { output.level = level } }
    var receivedSamples: Int { output.receivedSamples }
    var renderedSamples: Int { output.renderedSamples }
    var droppedPackets: Int { output.droppedPackets }
    var sessions = 0
    var didEnd: ((Int) -> Void)?
    var meter = SignalMeter()
    var active = false
    static let device = OutputDevice(id: 251, name: "BlackHole 2ch · 模拟", uid: "mock-blackhole")
    func start(device: OutputDevice) throws {
        guard device == Self.device else { throw MicError.message("unexpected output") }
        output.startOffline()
        sessions += 1
        active = true
    }
    func write(_ pcm: Data) {
        guard active else { return }
        output.write(pcm)
        let n = AVAudioFrameCount(pcm.count / 2)
        let buffer = AVAudioPCMBuffer(pcmFormat: HeadphoneBuffer.format, frameCapacity: n)!
        buffer.frameLength = n
        output.renderOffline(buffer)
        meter.add(buffer)
    }
    func flush() { output.flush() }
    func stop() {
        let wasActive = active
        active = false
        output.stop()
        if wasActive { didEnd?(sessions) }
    }
}

final class SimCapture: AssistantCapture {
    final class Stats {
        var exclusiveStarts = 0
        var reject = false
        var systemStarts = 0
        var systemOnly = false
        var starts = 0
        var stops = 0
        var blocks = 0
        var inUse = 0
        var maxInUse = 0
    }
    private let stats: Stats
    private var timer: DispatchSourceTimer?
    private var pump: TapPump?
    private var index = 0
    init(_ stats: Stats) { self.stats = stats }
    func start(_ app: AssistantApp, silenceLocal: Bool, report: @escaping (CaptureEvent) -> Void) {
        if stats.reject { report(.failed("拒绝回传测试")); return }
        if silenceLocal { stats.exclusiveStarts += 1 }
        if app == .wholeMac && silenceLocal && stats.systemOnly {
            stats.systemStarts += 1
            report(.binding(.systemMix))
        } else if app != .chatGPT || stats.systemOnly { report(.failed("wrong application")); return }
        let format = TestSignal.block(TestSignal.assistant, offset: 0, frames: 882, rate: 44100, channels: 2, interleaved: true).format
        do { pump = try TapPump(format: format, report: report) }
        catch { report(.failed("test encoder failed")); return }
        stats.starts += 1
        stats.inUse += 1
        stats.maxInUse = max(stats.maxInUse, stats.inUse)
        report(.started)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let block = TestSignal.block(TestSignal.assistant, offset: self.index, frames: 882, rate: 44100, channels: 2, interleaved: true)
            self.index += 882
            self.stats.blocks += 1
            self.pump?.submit(block.audioBufferList, stamp: ProcessInfo.processInfo.systemUptime)
        }
        self.timer = timer
        timer.resume()
    }
    func stopReporting(_ completion: @escaping (Bool) -> Void) {
        defer { completion(true) }
        guard timer != nil else { return }
        timer?.cancel()
        timer = nil
        pump?.cancel()
        pump = nil
        stats.stops += 1
        stats.inUse -= 1
    }
}

// Link the real receiver state to the real menu model, with an in-memory
// default input. The simulated Mac never calls Core Audio to change a device.
final class OfflineInputs: InputHardware {
    let local = InputDevice(id: 248, uid: "BuiltInMicrophoneDevice", name: "本机 · 模拟", role: .local)
    let remote = InputDevice(id: OfflineMicSink.device.id, uid: "BlackHole2ch_UID", name: "BlackHole 2ch · 模拟", role: .remote)
    var selected: InputDevice?
    var writes = 0
    var notify: (() -> Void)?
    func read() -> InputSnapshot {
        InputSnapshot(current: (selected ?? local).id, devices: [local, remote])
    }
    func select(_ device: InputDevice) throws {
        guard device == local || device == remote else { throw MicError.message("unexpected input") }
        selected = device
        writes += 1
        notify?()
    }
    func observe(_ changed: @escaping () -> Void) { notify = changed }
}

final class OfflineGuard: InputGuard {
    private(set) var alive = false
    var prepareCount = 0
    var shouldSucceed = true
    var delay = false
    var callback: ((Bool) -> Void)?
    func prepare(for input: InputDevice, ready: @escaping (Bool) -> Void) throws {
        prepareCount += 1
        alive = shouldSucceed
        if delay { callback = ready }
        else { ready(alive) }
    }
    func disarm() { alive = false }
}
