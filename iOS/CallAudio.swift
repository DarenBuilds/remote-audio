import AVFoundation
import UIKit

// Main queue only. The call, audio graph and encrypted transport have
// independent lifetimes. A graph repair never creates a new connection.
final class CallAudio {
    let device: PhoneAudio
    let output: HeadphoneBuffer
    private let clock: () -> Double
    private let automatic: Bool
    private var observers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var incarnation = 0
    private var graph = 0
    private var firstRoute: CallRoute?
    private var plan: AudioPlan = .engine
    private var uplink: MicUplink?
    private var wantsInput = false
    private var started = 0.0
    private var graphAt = 0.0
    private var lastProgress = 0.0
    private var lastCount = 0
    private var playbackRequired = true
    private var renderBaseline: UInt64 = 0
    private var lastRenderCount: UInt64 = 0
    private var lastRenderAt = 0.0

    // Only an explicit microphone-only choice may use the input-only plan.
    func requirePlayback(_ required: Bool) {
        playbackRequired = required
        if required && active && !paused && plan == .microphone {
            stage = 0
            suspendMedia()
            graph &+= 1
            device.configurationChanged = nil
            device.discardGraph()
            build()
        }
    }
    private var issueAt: Double?
    private var issue: String?
    private var retryAt: Double?
    private var stage = 0
    private var stableAt: Double?
    private var events: [[String: Any]] = []
    private var lastIssue: [String: Any]?
    private var applicationState = "foreground"
    // Do not keep a background recording alive during an interruption.
    // Wait for the OS to grant resumption of the same user's live call.
    private var pauseAt: Double?
    private var deadline: Date?
    private var resumeAt: Double?
    private var activationAt: Double?
    private var activationAttempts = 0
    private var activated = false
    private var interruptions: [Double] = []
    private var transientProfile = false
    private(set) var lastInterruption: UInt?
    private(set) var lastResumePermission: Bool?
    private(set) var repairs = 0
    var paused: Bool { pauseAt != nil }
    var pauseLabel: String {
        if transientProfile { return "正在确认原来的耳机" }
        return resumeAt == nil ? "系统暂时占用音频，等待允许恢复" : "正在恢复原来的通话"
    }
    var headphoneRoute: CallRoute? {
        guard ready, mode == .headphones, let firstRoute, firstRoute.headphoneOutput else { return nil }
        return firstRoute
    }
    private(set) var active = false
    private(set) var ready = false
    var onGateChanged: (() -> Void)?
    var onAudio: ((Float, [AACFrame], Double) -> Void)?
    var onStop: ((String, String) -> Void)?

    init(device: PhoneAudio, output: HeadphoneBuffer, automatic: Bool = true,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.device = device
        self.output = output
        self.automatic = automatic
        self.clock = clock
    }

    var mode: PlaybackMode {
        guard ready, plan != .microphone, let firstRoute, firstRoute.sameDevice(as: device.route) else {
            return ready ? .protectionUnavailable : .off
        }
        return device.playbackMode
    }

    func enableInput(_ value: Bool) {
        wantsInput = value
        uplink?.setEnabled(ready && value)
    }

    var elapsedMS: Int { Int(max(0, clock() - started) * 1000) }

    func snapshot(_ cause: String) -> [String: Any] {
        let tap = uplink?.activity
        let route = device.route
        var details: [String: Any] = [
            "event": cause, "after_ms": elapsedMS,
            "plan": plan.rawValue, "attempt": repairs + 1, "graph_ready": ready,
            "running": device.running, "voice_processing": device.voiceProcessing,
            "playback_required": playbackRequired, "output_callbacks": output.renderCycles &- renderBaseline,
            "playback": device.playbackMode.label, "route": route.ports,
            "started_route": firstRoute?.ports ?? [], "same_route": firstRoute?.sameDevice(as: route) ?? false,
            "tap_count": tap?.count ?? 0, "tap_frames": tap?.frames ?? 0, "tap_rate": tap?.rate ?? 0,
            "app": applicationState, "device": device.details
        ]
        if let stamp = tap?.last { details["last_input_age_ms"] = Int(max(0, ProcessInfo.processInfo.systemUptime - stamp) * 1000) }
        details["paused"] = paused
        details["interruption_reason"] = lastInterruption
        details["should_resume"] = lastResumePermission
        details["resume_attempts"] = activationAttempts
        if let issue { details["pending_issue"] = issue }
        return details
    }

    var diagnostics: [String: Any] {
        var data: [String: Any] = ["recovery_count": repairs, "events": events]
        data["last_issue"] = lastIssue
        if active { data["current"] = snapshot("sample") }
        return data
    }

    private func note(_ cause: String, fault: Bool = false, error: Error? = nil) {
        var value = snapshot(cause)
        if let error { value["error_code"] = (error as NSError).code }
        if fault { lastIssue = value }
        events.append(value)
        if events.count > 16 { events.removeFirst(events.count - 16) }
    }

    func start() {
        guard !active else { return }
        incarnation &+= 1
        active = true
        wantsInput = false
        ready = false
        started = clock()
        firstRoute = nil
        clearPause()
        lastInterruption = nil
        lastResumePermission = nil
        interruptions = []
        stage = 0
        repairs = 0
        events = []
        lastIssue = nil
        stableAt = nil
        issue = nil
        issueAt = nil
        retryAt = nil
        applicationState = "foreground"
        if automatic {
            observeSession()
            let current = incarnation
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 0.12, repeating: .milliseconds(150), leeway: .milliseconds(15))
            timer.setEventHandler { [weak self] in
                guard let self, self.incarnation == current else { return }
                self.poll()
            }
            self.timer = timer
            timer.resume()
        }
        output.prepareForCall(speaker: false)
        build()
    }

    private func build() {
        guard active else { return }
        retryAt = nil
        issue = nil
        issueAt = nil
        graph &+= 1
        let current = graph
        let input = MicUplink(reference: output.reference)
        uplink = input
        input.onAudio = { [weak self] level, packets, stamp in
            guard let self, self.graph == current, self.ready, self.wantsInput else { return }
            self.onAudio?(level, packets, stamp)
        }
        input.onFailure = { [weak self] in
            guard let self, self.active, self.graph == current else { return }
            self.terminate("encoder_failed", "麦克风编码失败")
        }
        device.configurationChanged = { [weak self] in
            guard let self, self.active, self.graph == current else { return }
            self.note("configuration_changed")
            self.poll()
        }
        graphAt = clock()
        lastProgress = graphAt
        lastCount = 0
        renderBaseline = output.renderCycles
        lastRenderCount = renderBaseline
        if stage < 2 { plan = .engine }
        else if playbackRequired || (stage == 2 && firstRoute?.builtIn == true) { plan = .voiceUnit }
        else { plan = .microphone }
        do {
            try device.start(plan: plan, output: output) { [weak input] buffer in input?.submit(buffer) }
            graphAt = clock()
            lastProgress = graphAt
            lastRenderAt = graphAt
            let route = device.route
            if firstRoute == nil && route.complete { firstRoute = route }
            note("graph_started")
            poll()
        } catch {
            let route = device.route
            if firstRoute == nil && route.complete { firstRoute = route }
            note("start_failed", fault: true, error: error)
            scheduleRepair()
        }
    }

    // During a repair close both media gates synchronously, including the
    // playback reference, decoder and AAC from the previous input generation.
    private func suspendMedia() {
        let changed = ready
        ready = false
        stableAt = nil
        uplink?.setEnabled(false)
        output.flush()
        if changed { onGateChanged?() }
    }

    private func scheduleRepair() {
        guard active else { return }
        guard plan != .microphone, stage < 3, repairs < 6 else {
            terminate("recovery_exhausted", playbackRequired ? "双向通话未能接通，已停止" : "麦克风未能恢复，已停止")
            return
        }
        suspendMedia()
        graph &+= 1
        device.configurationChanged = nil
        uplink = nil
        device.discardGraph()
        repairs += 1
        stage += 1
        issueAt = nil
        issue = nil
        // Give the system a short time to settle, without deactivating the
        // whole AVAudioSession or spinning while the same error persists.
        retryAt = clock() + (stage == 3 && playbackRequired ? 0.65 : 0.25)
        onGateChanged?()
    }

    private func unhealthy(_ cause: String, now: Double, grace: Double) {
        if issueAt == nil {
            issueAt = now
            issue = cause
            note(cause, fault: true)
            suspendMedia()
        }
        if issue != cause {
            // Keep the original deadline even if the fault changes shape.
            issue = cause
            note(cause, fault: true)
        }
        guard let issueAt, now - issueAt >= grace else { return }
        if cause == "route_incomplete" {
            // An inactive graph can itself leave the session without an
            // input. Try reactivating it once, only for a known internal
            // route. Never guess a route on startup or after an unplug.
            guard firstRoute?.builtIn == true, stage == 0, plan == .engine else {
                terminate(cause, "没有可用的音频设备，请检查后重新通话")
                return
            }
        }
        scheduleRepair()
    }

    func poll() {
        guard active else { return }
        let now = clock()
        if paused { continueAfterPause(now); return }
        let route = device.route
        if let firstRoute, !firstRoute.sameDevice(as: route) {
            if firstRoute.temporaryBluetoothChange(to: route) {
                pauseForSystem(reason: nil, profile: true)
                return
            }
            // Never migrate an active mic or play a headset reply on speakers.
            guard firstRoute.builtIn && route.internalOrMissing else {
                terminate("route_changed", "音频设备已切换，请重新开始")
                return
            }
        }
        if let retryAt {
            if now >= retryAt { build() }
            return
        }
        guard route.complete else {
            unhealthy("route_incomplete", now: now, grace: 1.25)
            return
        }
        if firstRoute == nil { firstRoute = route }
        guard device.running else {
            unhealthy("engine_stopped", now: now, grace: 0.25)
            return
        }
        let count = uplink?.activity.count ?? 0
        if count != lastCount {
            lastProgress = now
            lastCount = count
        }
        if now - lastProgress >= 1.25 {
            unhealthy(count == 0 ? "no_input_callback" : "input_stalled", now: now, grace: 0.15)
            return
        }
        if plan != .microphone, route.builtIn, device.playbackMode != .speaker {
            unhealthy("processing_unavailable", now: now, grace: 0.35)
            return
        }
        if playbackRequired {
            guard device.playbackMode.permitsAudio else {
                unhealthy("no_playback", now: now, grace: 0.35)
                return
            }
            let renders = output.renderCycles
            if renders != lastRenderCount {
                lastRenderCount = renders
                lastRenderAt = now
            }
            if now - lastRenderAt >= 1.25 {
                unhealthy(renders == renderBaseline ? "no_output_callback" : "output_stalled",
                          now: now, grace: 0.15)
                return
            }
            guard renders &- renderBaseline >= 2 else { return }
        }
        // A positive isRunning alone is insufficient. Even muted and
        // pre-handshake taps count valid buffers without encoding any audio.
        guard count >= 2, now - graphAt >= 0.10 else { return }
        if ready {
            if let stableAt, now - stableAt >= 30 { stage = plan == .voiceUnit ? 2 : 0 }
            return
        }
        if issueAt != nil && now - lastProgress > 0.05 { return }
        issue = nil
        issueAt = nil
        output.reference.configure(speaker: device.playbackMode == .speaker && plan != .microphone)
        ready = true
        stableAt = now
        uplink?.setEnabled(wantsInput)
        note(repairs == 0 ? "audio_ready" : "audio_recovered")
        onGateChanged?()
    }

    private func terminate(_ cause: String, _ message: String) {
        guard active else { return }
        // Keep the concrete last OS/engine fault distinct from the
        // decision to stop retrying.
        note(cause, fault: cause != "recovery_exhausted" || lastIssue == nil)
        if let onStop { onStop(cause, message) } else { stop() }
    }

    func stop() {
        guard active else { return }
        active = false
        incarnation &+= 1
        graph &+= 1
        timer?.cancel()
        timer = nil
        retryAt = nil
        device.configurationChanged = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        ready = false
        wantsInput = false
        uplink?.setEnabled(false)
        uplink = nil
        output.flush()
        output.reference.configure(speaker: false)
        device.stop()
        firstRoute = nil
        clearPause()
    }

    // Handle only events belonging to this call. Delayed "ended" events
    // must not terminate or restart a newer user-initiated call.
    func interruption(began: Bool, reason: UInt = 0, shouldResume: Bool = false) {
        guard active else { return }
        if began {
            lastInterruption = reason
            lastResumePermission = nil
            switch reason {
            case 0: pauseForSystem(reason: reason, profile: false)
            case 2: terminate("hardware_mic_muted", "系统已关闭内置麦克风，请重新开始")
            case 4: terminate("route_disconnected", "音频设备已断开，请重新开始")
            case 5: terminate("device_locked", "设备锁定，通话已停止")
            default: terminate("system_restriction", "系统暂停了麦克风，请重新开始")
            }
        } else {
            guard paused, !transientProfile, resumeAt == nil else { return }
            lastResumePermission = shouldResume
            note("interruption_ended")
            guard shouldResume else {
                terminate("resume_not_allowed", "系统未允许继续通话，请点开始通话")
                return
            }
            resumeAt = clock()
            activationAt = clock() + 0.25
            onGateChanged?()
        }
    }

    private func clearPause() {
        pauseAt = nil
        deadline = nil
        resumeAt = nil
        activationAt = nil
        activationAttempts = 0
        activated = false
        transientProfile = false
    }

    private func pauseForSystem(reason: UInt?, profile: Bool) {
        guard active else { return }
        let now = clock()
        if let firstRoute, firstRoute.bluetooth && !firstRoute.identifiedBluetooth {
            terminate("resume_route_changed", "无法确认原来的耳机，请重新开始")
            return
        }
        if !paused {
            interruptions.removeAll { now - $0 > 30 }
            guard interruptions.count < 5, firstRoute?.complete == true else {
                terminate("interruption_limit", "音频反复中断，请检查设备后重新开始")
                return
            }
            interruptions.append(now)
            pauseAt = now
            deadline = Date().addingTimeInterval(45)
        } else if profile { return }
        // A real interruption takes precedence over a Bluetooth renegotiation.
        transientProfile = profile
        resumeAt = profile ? now : nil
        activationAt = profile ? now + 0.4 : nil
        activated = false
        activationAttempts = 0
        if let reason { lastInterruption = reason }
        note(profile ? "bluetooth_profile_change" : "interruption_began", fault: true)
        retryAt = nil
        issue = nil
        issueAt = nil
        suspendMedia()
        graph &+= 1
        device.configurationChanged = nil
        uplink = nil
        device.discardGraph()
        onGateChanged?()
    }

    private func continueAfterPause(_ now: Double) {
        guard let pauseAt else { return }
        if now - pauseAt >= 45 || deadline.map({ Date() >= $0 }) == true {
            terminate("interruption_timeout", "音频暂停超过 45 秒，通话已停止")
            return
        }
        guard let resumeAt, let activationAt, now >= activationAt else { return }
        guard let firstRoute else {
            terminate("route_changed", "无法确认原设备，请重新开始")
            return
        }
        // A media app may keep the Bluetooth media profile for the whole
        // video. While only the profile changed, do not take its session back
        // or build an input graph. The common 45 s deadline still applies.
        if transientProfile {
            let current = device.route
            if current.complete && firstRoute.temporaryBluetoothChange(to: current) { return }
        }
        if !activated {
            activationAttempts += 1
            do {
                try device.reactivate()
                activated = true
                note("session_reactivated")
            } catch {
                note("reactivation_failed", fault: true, error: error)
                // A competing foreground app may still own the session.
                // Never keep requesting audio permission in the background.
                if activationAttempts >= 3 {
                    terminate("reactivation_denied", "音频仍被占用，请回到 Remote Audio 重新开始")
                } else {
                    self.activationAt = now + Double(activationAttempts)
                }
                return
            }
        }
        let route = device.route
        guard firstRoute.sameDevice(as: route) else {
            if now - resumeAt < 3 && (!route.complete || firstRoute.temporaryBluetoothChange(to: route)) { return }
            terminate("resume_route_changed", "音频设备已改变，请确认后重新通话")
            return
        }
        note("resume_original_route")
        clearPause()
        onGateChanged?()
        // Never restore a stale encoder, player, input queue or graph callback.
        build()
    }

    func routeChanged(_ reason: AVAudioSession.RouteChangeReason, previous: CallRoute? = nil) {
        guard active else { return }
        let current = device.route
        let sameInternal = firstRoute?.builtIn == true && previous?.builtIn == true && current.builtIn
        if paused {
            // A wired jack cannot identify what was reinserted while the
            // graph was suspended. Do not resume after a known removal.
            if reason == .oldDeviceUnavailable && firstRoute?.bluetooth != true && !sameInternal {
                terminate("route_disconnected", "音频设备已断开，请重新开始")
                return
            }
            note("paused_route_" + String(reason.rawValue))
            poll()
            return
        }
        if reason == .oldDeviceUnavailable, let firstRoute, firstRoute.identifiedBluetooth,
           previous == firstRoute, current == firstRoute {
            // A delayed OS route notification may arrive after a profile
            // transition already ended. Gate first, then recheck both UIDs.
            pauseForSystem(reason: nil, profile: true)
            return
        }
        if reason == .oldDeviceUnavailable && !sameInternal &&
                firstRoute?.temporaryBluetoothChange(to: current) != true {
            terminate("route_disconnected", "音频设备已切换，请重新开始")
            return
        }
        note("route_notification_" + String(reason.rawValue))
        poll()
    }

    func mediaReset(lost: Bool) {
        guard active else { return }
        terminate(lost ? "media_services_lost" : "media_services_reset", "音频服务已重置，请重新开始")
    }

    private func observeSession() {
        let current = incarnation
        func observe(_ name: Notification.Name, _ handler: @escaping (CallAudio, Notification) -> Void) {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                // Avoid re-entering a session configuration or activation
                // from a synchronous route callback.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active, self.incarnation == current else { return }
                    handler(self, note)
                }
            }
            observers.append(token)
        }
        observe(AVAudioSession.interruptionNotification) { owner, note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            guard let type else {
                owner.terminate("system_restriction", "系统音频状态不明确，请重新开始")
                return
            }
            let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue ?? 0
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            owner.interruption(began: type != AVAudioSession.InterruptionType.ended.rawValue, reason: reason,
                               shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
        }
        observe(AVAudioSession.routeChangeNotification) { owner, note in
            let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            owner.routeChanged(AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown,
                               previous: previous.map { CallRoute($0) })
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { owner, _ in owner.mediaReset(lost: false) }
        observe(AVAudioSession.mediaServicesWereLostNotification) { owner, _ in owner.mediaReset(lost: true) }
        observe(UIApplication.didEnterBackgroundNotification) { owner, _ in
            owner.applicationState = "background"
            owner.note("background")
        }
        observe(UIApplication.didBecomeActiveNotification) { owner, _ in
            owner.applicationState = "foreground"
            owner.note("foreground")
            owner.poll()
        }
    }

    deinit { stop() }
}
