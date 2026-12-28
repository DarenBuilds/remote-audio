import Foundation
import Combine

/// Only start() grants an intent to capture. A temporary disconnect may
/// preserve that intent for the same phone's still-running recording session.
/// Any stop, app change, failure or different HELLO session revokes it.
final class ReturnController: ObservableObject {
    @Published private(set) var selected: AssistantApp?
    @Published private(set) var armed = false
    @Published private(set) var available = false
    @Published private(set) var level: Float = 0
    @Published private(set) var status = "连接 iPad 后，选择助手并点「开始回传」"
    @Published private(set) var link: PlaybackLink?
    private(set) var matchedProcesses = 0
    private(set) var captureStarted = false
    var localPlaybackSuppressed: Bool { automatic && captureStarted && available && capture != nil }
    private(set) var replyConfirmed = false
    private var replySince: Double?
    private var previousAudible: Int?
    private(set) var failure: String?
    private(set) var outputBinding: TapTarget.OutputBinding?
    private(set) var bridgeInputObserved = false
    // This can stay unknown while the serialized HAL teardown is pending.
    @Published private(set) var playbackReleased: Bool?
    private(set) var releasing = false
    private var lastReport = -Double.infinity
    private var systemSession: UUID?
    // A status report alone never grants permission. Require a current
    // authenticated terminal, active listen lease and healthy playback.
    var systemReady: Bool {
        guard let sender, sender.supportsTerminal, sender.listening, available,
              let report = link?.report, report.readiness == .ready, report.mode.permitsAudio,
              ProcessInfo.processInfo.systemUptime - lastReport <= 5 else { return false }
        return report.mode != .speaker || report.voiceProcessing
    }
    var awaitingSystemAudio: Bool {
        guard selected == .wholeMac, automatic, let firstCallback else { return false }
        return lastSignal == nil && ProcessInfo.processInfo.systemUptime - firstCallback > 12
    }
    private let makeCapture: () -> AssistantCapture?
    private var capture: AssistantCapture?
    private var sender: ReturnSender?
    private var consent: UUID?
    private(set) var automatic = false
    var onSelection: ((AssistantApp?) -> Void)?
    var onReturnCancelled: (() -> Void)?
    private var generation = 0
    private var captureRevision = 0
    private var expiry: DispatchWorkItem?
    private var expiresAt: Double?
    private var lastCallback: Double?
    private var lastSignal: Double?
    private var firstCallback: Double?
    private var guardrail = MonitorGuard()
    private var held: (frames: [AACFrame], stamp: Double)?

    func noteMicrophone(_ pcm: Data, at stamp: Double) {
        guard armed, capture != nil else { return }
        guardrail.noteMicrophone(pcm, at: stamp)
    }

    init(makeCapture: @escaping () -> AssistantCapture? = {
        if #available(macOS 14.2, *) { return AssistantTap() }
        return nil
    }) { self.makeCapture = makeCapture }

    var canStart: Bool { !armed && sender != nil && selected != nil }
    var waitingForPlayback: Bool { armed && !available }
    private var waitingHint: String {
        if let link, !link.report.mode.permitsAudio { return link.report.instruction }
        if sender?.supportsReports == false { return "请在 iPad 打开播放。首版需耳机，请升级 iPad 端" }
        return "等待 iPad 开启「双向通话」"
    }
    private var readyHint: String {
        if selected == .wholeMac { return "正在准备通话" }
        if selected == nil { return "先选助手，再点「开始回传」" }
        if sender == nil { return "请连接 iPad" }
        return available ? "点「开始回传」，仅发送所选助手的声音" : waitingHint
    }
    var frameCount: Int { sender?.sent ?? 0 }

    func choose(_ app: AssistantApp?) {
        if app != selected { stop(); selected = app; status = readyHint; onSelection?(app) }
    }

    func connected(_ sender: ReturnSender?) {
        if self.sender != nil { disconnected(explicit: false) }
        if sender?.session != consent || hasExpired { stop() }
        self.sender = sender
        outputBinding = nil
        bridgeInputObserved = false
        guard let sender else { status = "对端为单向版，仅传麦克风"; return }
        status = readyHint
        sender.onReport = { [weak self, weak sender] link in
            guard let self, self.sender === sender else { return }
            self.observePlayout(link.report)
            self.link = link
            self.lastReport = ProcessInfo.processInfo.systemUptime
            if self.waitingForPlayback { self.status = self.waitingHint }
            else if self.selected != nil && !self.available && !self.armed &&
                    (self.status.hasPrefix("等待 iPad") || self.status.hasPrefix("iPad 正在") ||
                     self.status.hasPrefix("请在 iPad")) { self.status = self.readyHint }
        }
        sender.onListeningChanged = { [weak self, weak sender] receives in
            guard let self, let sender, self.sender === sender else { return }
            self.available = receives
            if receives {
                if self.hasExpired { self.stop() }
                self.expiry?.cancel()
                self.expiry = nil
                self.expiresAt = nil
                if self.armed { self.activate() }
                else { self.status = self.readyHint }
            } else {
                if self.automatic { self.pauseAutomatic() }
                else { self.suspend() }
                self.link = nil
                self.status = self.waitingHint
            }
        }
        sender.heartbeat()
    }

    private func observePlayout(_ report: PlaybackReport) {
        guard automatic && captureStarted && report.mode.permitsAudio,
              let sender, sender.supportsTerminal, let played = report.playedStream,
              played != 0, played == sender.stream, lastSignal != nil else { return }
        if previousAudible != report.audibleRenders {
            replyConfirmed = true
            replySince = nil
            previousAudible = report.audibleRenders
        }
    }

    func disconnected(explicit: Bool) {
        if explicit || selected == .wholeMac { stop() } else { suspend() }
        link = nil
        sender?.onReport = nil
        sender?.onListeningChanged = nil
        sender?.close()
        sender = nil
        available = false
        status = armed ? "已暂停，等待原会话重连" : "连接 iPad 后，选择助手并点「开始回传」"
    }

    func startSystem(_ session: UUID) {
        guard selected == .wholeMac, canStart, systemReady, sender?.session == session else { return }
        systemSession = session
        arm(automatic: true)
    }

    func start(automatic: Bool = false) {
        guard selected != .wholeMac else { return }
        arm(automatic: automatic)
    }

    private func arm(automatic: Bool) {
        guard canStart, let sender, !automatic || sender.listening else { return }
        failure = nil
        self.automatic = automatic
        consent = sender.session
        armed = true
        // The Mac user may explicitly arm the return before the iPad switch is
        // on. Never install a tap until the current phone grants its lease.
        if sender.listening { activate() }
        else { suspend(); status = waitingHint }
    }

    private func activate() {
        guard armed, capture == nil, let selected, let sender, sender.listening,
              sender.session == consent else { return }
        if selected == .wholeMac && (!automatic || sender.session != systemSession || !systemReady) { return }
        guard let capture = makeCapture() else {
            stop()
            status = "回传需 macOS 14.2 或更新版本"
            return
        }
        generation += 1
        let token = generation
        self.capture = capture
        captureRevision &+= 1
        releasing = false
        playbackReleased = nil
        status = "准备回传，请按提示允许系统音频"
        var stream: UInt32?
        capture.start(selected, silenceLocal: automatic) { [weak self, weak sender] event in
            guard let self, let sender, token == self.generation, self.armed,
                  sender === self.sender, sender.listening else { return }
            switch event {
            case .binding(let role):
                self.outputBinding = role
                if role == .primaryWithBridgeInput { self.bridgeInputObserved = true }
            case .waiting:
                self.status = selected == .skydive
                    ? "未找到 Skydive 播放流。若由 ChatGPT / Codex 发声，请停止并改选它"
                    : "未找到 \(selected.rawValue) 播放流，请让助手发声"
            case .preparing(let count):
                self.matchedProcesses = count
                self.status = selected == .wholeMac ? "如有系统提示，请在 Mac 上允许录制系统音频。" : "已找到助手，请在系统提示中允许录制音频"
            case .started:
                self.captureStarted = true
                self.previousAudible = nil
                self.lastCallback = ProcessInfo.processInfo.systemUptime
                self.firstCallback = self.lastCallback
                self.status = selected == .wholeMac ? "通话中" : "已开启，等待助手发声"
            case let .audio(frames, rms, stamp, trace):
                guard self.firstCallback != nil else { return }
                if selected == .wholeMac {
                    guard self.automatic, self.systemSession == sender.session, self.systemReady else { return }
                }
                self.lastCallback = stamp
                switch self.guardrail.check(trace, at: stamp) {
                case .hold:
                    // A short voiced syllable can match by chance. Hold one
                    // batch until the next comparison, rather than dropping it.
                    self.held = (frames, stamp)
                    return
                case .stop:
                    self.stop()
                    self.status = "为防止回声，已停止通话。请关闭其他应用的麦克风监听。"
                    self.failure = self.status
                    return
                case .allow: break
                }
                // System audio denial can be indistinguishable from silence.
                // Do not announce or send a stream before real signal arrives.
                if rms > 0.0001 {
                    if self.automatic && sender.supportsTerminal && self.replySince == nil {
                        self.replySince = stamp
                    }
                    self.lastSignal = stamp
                    if stream == nil { stream = sender.beginStream() }
                    let label = selected == .wholeMac ? "通话中" : "正在回传助手声音"
                    if self.status != label { self.status = label }
                }
                guard let stream else { return }
                self.level = rms
                if let held = self.held {
                    self.held = nil
                    for frame in held.frames { sender.transmit(frame, stamp: held.stamp, stream: stream) }
                }
                for frame in frames { sender.transmit(frame, stamp: stamp, stream: stream) }
            case .failed(let reason):
                self.stop()
                self.failure = reason
                self.status = reason
            }
        }
    }

    func heartbeat() {
        sender?.heartbeat()
        let now = ProcessInfo.processInfo.systemUptime
        if link != nil && now - lastReport > 5 {
            link = nil
            if waitingForPlayback { status = waitingHint }
        }
        guard let lastCallback, armed, capture != nil else { return }
        if automatic {
            // Pauses between questions do not revoke a live user's grant.
            // Detect missing playback only while there is a real reply.
            if let began = replySince, let signal = lastSignal, now - began > 6 &&
                (!replyConfirmed || signal - began > 3) {
                stop()
                status = "未能确认远端播放，已停止接管"
                failure = status
            } else if let lastSignal, now - lastSignal > 1 {
                status = selected == .wholeMac ? "通话中" : "已开启，等待助手发声"
                if replyConfirmed { replySince = nil }
            }
            return
        }
        if lastSignal != nil && now - lastCallback > 20 {
            stop()
            status = "助手播放流中断，请重新开启回传"
        } else if lastSignal == nil, let firstCallback, now - firstCallback > 30 {
            stop()
            status = "未检测到助手声音，请检查系统音频录制权限"
        } else if lastSignal == nil, let firstCallback, now - firstCallback > 8 {
            status = "请让助手发声，或检查系统音频权限"
        } else if let lastSignal, now - lastSignal > 1 {
            status = "已开启，等待助手发声"
        }
    }

    func pauseAutomatic() {
        guard automatic else { return }
        automatic = false
        stop()
    }

    func manualStop() {
        onReturnCancelled?()
        stop()
    }

    func stop() {
        if automatic { onReturnCancelled?() }
        automatic = false
        systemSession = nil
        consent = nil
        armed = false
        expiry?.cancel()
        expiry = nil
        expiresAt = nil
        suspend()
        status = "回传已关闭"
    }

    private var hasExpired: Bool {
        guard let expiresAt else { return false }
        return ProcessInfo.processInfo.systemUptime >= expiresAt
    }

    private func suspend() {
        generation += 1
        sender?.endStream()
        let ending = capture
        let token = captureRevision
        capture = nil
        if ending != nil { releasing = true }
        ending?.stopReporting { [weak self] success in
            guard let self, self.captureRevision == token, self.capture == nil else { return }
            self.releasing = false
            self.playbackReleased = success
            if !success { self.status = "请检查本机播放是否已恢复" }
        }
        level = 0
        lastCallback = nil
        lastSignal = nil
        firstCallback = nil
        matchedProcesses = 0
        captureStarted = false
        replyConfirmed = false
        replySince = nil
        previousAudible = nil
        guardrail = MonitorGuard()
        held = nil
        guard armed, expiry == nil else { return }
        expiresAt = ProcessInfo.processInfo.systemUptime + 45
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.hasExpired else { return }
            self.stop()
            self.status = "等待超时，请重新开启回传"
        }
        expiry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: item)
    }
}
