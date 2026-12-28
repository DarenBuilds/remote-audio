#if DUPLEX_SCENARIO && targetEnvironment(simulator)
import SwiftUI
import AVFoundation
import UIKit

// A simulator-only application with the shipping PhoneView and PhoneMic.
// This class never asks for microphone permission or accesses an input node.
final class OfflinePadAudio: PhoneAudio {
    // Simulated route readiness only. Manual rendering cannot run Apple's AEC.
    var playbackMode: PlaybackMode = .speaker
    var voiceProcessing = true
    var route: CallRoute {
        playbackMode == .speaker ? CallRoute([.builtInMic], [.builtInSpeaker]) : CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["in:fixture", "out:fixture"])
    }
    var configurationChanged: (() -> Void)?
    private(set) var starts = 0
    private(set) var deliveredNotifications = 0
    private(set) var lastDiscardLevel = 0
    private(set) var lastDiscardAt = 0.0
    var afterRender: (() -> Void)?
    private let notifications = GraphNotifications()
    var details: [String: Any] { ["manual_rendering": true, "builds": starts] }

    func injectConfigurationStop() {
        timer?.cancel()
        timer = nil
        guard let engine else { return }
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
    var injectEcho = false
    var injectedBlocks = 0
    var injectedEnergy: Float = 0
    var running: Bool { engine?.isRunning == true }
    private var engine: AVAudioEngine?
    private var timer: DispatchSourceTimer?
    private var offset = 0
    var meter = SignalMeter()
    var backgroundBlocks = 0
    var backgroundReplies = 0
    var renderErrors = 0

    func requestPermission(_ completion: @escaping (Bool) -> Void) { completion(true) }
    func start(plan: AudioPlan, output: HeadphoneBuffer, input: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let engine = AVAudioEngine()
        let source = output.node()
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: HeadphoneBuffer.format)
        try engine.enableManualRenderingMode(.offline, format: HeadphoneBuffer.format, maximumFrameCount: 1024)
        try engine.start()
        self.engine = engine
        starts += 1
        notifications.watch(engine) { [weak self] in
            self?.deliveredNotifications += 1
            self?.configurationChanged?()
        }
        // The graph started, but the first hardware reconfiguration stopped
        // it before the first network heartbeat, on exactly the same route.
        if starts == 1 { engine.stop(); return }
        let rendered = AVAudioPCMBuffer(pcmFormat: HeadphoneBuffer.format, frameCapacity: 1024)!
        var delay = [[Float]](repeating: [Float](repeating: 0, count: 960), count: 4)
        var head = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let raw = TestSignal.block(TestSignal.microphone, offset: self.offset)
            if self.injectEcho {
                let ptr = raw.floatChannelData![0]
                for i in 0..<960 {
                    ptr[i] = delay[head][i] * 0.38
                    self.injectedEnergy += ptr[i] * ptr[i]
                }
                self.injectedBlocks += 1
            }
            input(raw)
            self.offset += 960
            do {
                let result = try engine.renderOffline(960, to: rendered)
                if result == .success {
                    delay[head] = Array(UnsafeBufferPointer(start: rendered.floatChannelData![0], count: 960))
                    head = (head + 1) % delay.count
                    let before = self.meter.detected
                    self.meter.add(rendered)
                    if UIApplication.shared.applicationState == .background {
                        self.backgroundBlocks += 1
                        self.backgroundReplies += self.meter.detected - before
                    }
                } else { self.renderErrors += 1 }
            } catch { self.renderErrors += 1 }
            let callback = self.afterRender
            self.afterRender = nil
            callback?()
        }
        self.timer = timer
        timer.resume()
    }

    func stop() { discardGraph() }
    func discardGraph() {
        lastDiscardLevel = meter.detected
        lastDiscardAt = ProcessInfo.processInfo.systemUptime
        afterRender = nil
        if let engine {
            // Deliberately queue an old graph event before disposal.
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        }
        notifications.clear()
        timer?.cancel()
        timer = nil
        engine?.stop()
        engine = nil
    }
}

@MainActor final class PadScenario: ObservableObject {
    let mic: PhoneMic
    let source: OfflinePadAudio
    private var timer: Timer?
    private var phase = "idle"
    private var phaseAt: Double = 0
    private var started: Double = 0
    private var lastCount = 0
    private var postedAt = 0.0
    private var backgroundStart: Double?
    private var evidence: [String: Any] = [:]
    private let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("scenario.json")
    init() {
        let source = OfflinePadAudio()
        self.source = source
        mic = PhoneMic(pairing: LocalFixture.pair, audio: source, diagnosticsEnabled: true,
                       validAddress: { $0.host == LocalFixture.pair.host && $0.port == LocalFixture.pair.port })
    }

    func run() {
        guard phase == "idle" else { return }
        let lifecycle = LifecycleCheck.run()
        evidence["lifecycle"] = lifecycle
        evidence["lifecycle_ok"] = lifecycle.values.allSatisfy { $0 } && lifecycle.count >= 59
        started = ProcessInfo.processInfo.systemUptime
        func route(_ outputs: [AVAudioSession.Port], _ processing: Bool = true,
                   _ inputs: [AVAudioSession.Port] = [.builtInMic], ready: Bool = true) -> PlaybackMode {
            DeviceAudio.mode(inputs: inputs, outputs: outputs, processing: processing, playerReady: ready)
        }
        evidence["safe_routes"] = route([.builtInSpeaker]) == .speaker &&
            route([.builtInSpeaker], false) == .protectionUnavailable &&
            route([.builtInSpeaker], true, [.usbAudio]) == .unsupported &&
            route([.builtInSpeaker], true, [], ready: true) == .unsupported &&
            route([.builtInSpeaker], ready: false) == .failed &&
            route([.headphones]) == .headphones && route([.bluetoothHFP], true, [.bluetoothHFP]) == .headphones &&
            route([.bluetoothLE]) == .headphones && route([.usbAudio]) == .headphones &&
            route([]) == .unsupported && route([.headphones, .airPlay]) == .unsupported &&
            route([.airPlay]) == .unsupported && route([.builtInReceiver]) == .unsupported
        evidence["native_aec_tested"] = false
        evidence["speaker_default_start_idle"] = mic.wantsPlayback && !mic.active && !source.running &&
            !mic.sending && !mic.receiving
        // Do not touch the switch before the first start.
        mic.mainButton()
        advance("first_connection")
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func advance(_ next: String) {
        phase = next
        phaseAt = ProcessInfo.processInfo.systemUptime
        snapshot()
    }

    private func snapshot() {
        evidence["phase"] = phase
        evidence["phone_status"] = mic.status
        evidence["return_status"] = mic.returnStatus
        evidence["rendered_output"] = source.meter.values
        evidence["background_blocks"] = source.backgroundBlocks
        evidence["background_reply_blocks"] = source.backgroundReplies
        evidence["render_errors"] = source.renderErrors
        evidence["queue"] = mic.playback.snapshot.queued
        evidence["rendered_samples"] = mic.playback.snapshot.rendered
        evidence["active"] = mic.active
        evidence["sending"] = mic.sending
        evidence["receiving"] = mic.receiving
        try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys, .prettyPrinted]).write(to: file, options: .atomic)
    }

    // AVAudioSession posts synchronously. CallAudio handles it on the next
    // main-queue turn. Inject at an offline render boundary so a separate
    // run-loop timer cannot race an already enqueued synthetic audio block.
    // Require zero extra rendered replies from the instant of notification.
    private func postInterruption(entering next: String) {
        advance("preparing_" + next)
        source.afterRender = { [weak self] in
            guard let self else { return }
            self.lastCount = self.source.meter.detected
            self.postedAt = ProcessInfo.processInfo.systemUptime
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: 0])
            self.advance(next)
        }
    }

    private func pauseChecks(_ name: String) -> Bool {
        let flags = ["call_remains_active": mic.active, "engine_stopped": !source.running,
                     "uplink_gated": !mic.sending, "reply_gated": !mic.receiving,
                     "queue_flushed": mic.playback.snapshot.queued == 0,
                     "pause_visible": mic.status.contains("系统暂时占用"),
                     "stop_after_notification": source.lastDiscardAt >= postedAt,
                     "no_reply_before_stop": source.lastDiscardLevel == lastCount,
                     "no_reply_after_stop": source.meter.detected == source.lastDiscardLevel,
                     "no_reply_after_notification": source.meter.detected == lastCount]
        evidence[name + "_checks"] = flags
        evidence[name + "_gate_ms"] = Int((source.lastDiscardAt - postedAt) * 1000)
        evidence[name + "_reply_delta"] = source.meter.detected - lastCount
        return flags.values.allSatisfy { $0 }
    }

    private func fail(_ reason: String) {
        evidence["failure"] = reason
        evidence["failed_at"] = phase
        evidence["status_at_failure"] = mic.status
        evidence["return_at_failure"] = mic.returnStatus
        evidence["passed"] = false
        timer?.invalidate()
        mic.stop()
        advance("failed")
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - phaseAt
        guard now - started < 125, elapsed < 55 else { fail("timeout"); return }
        switch phase {
        case "first_connection":
            if mic.sending && mic.receiving && source.meter.replyOnly && source.meter.detected > 30 {
                evidence["duplex_started"] = mic.returnStatus.contains("内置扬声器")
                evidence["initial_repair_ms"] = Int((now - started) * 1000)
                evidence["startup_recovered"] = source.starts == 2 && source.running && mic.active && mic.sending
                source.injectEcho = true
                advance("echo_path")
            }
        case "echo_path":
            if elapsed > 1.5 {
                source.injectEcho = false
                let corrections = mic.playback.reference.correctedBlocks
                evidence["simulated_echo_blocks"] = source.injectedBlocks
                evidence["corrected_echo_blocks"] = corrections
                evidence["acoustic_path"] = source.injectedBlocks > 50 && source.injectedEnergy > 25 &&
                    corrections * 10 >= source.injectedBlocks * 8 && mic.receiving && mic.sending
                advance("background_ready")
            }
        case "background_ready":
            if source.backgroundBlocks > 0 && backgroundStart == nil { backgroundStart = now }
            if let start = backgroundStart, now - start >= 30, source.backgroundReplies > 1000 {
                evidence["background_seconds"] = now - start
                advance("background_seen")
            }
        case "background_seen":
            if UIApplication.shared.applicationState == .active {
                evidence["foreground_resumed"] = mic.sending && mic.receiving
                mic.setPlayback(false)
                lastCount = source.meter.detected
                advance("return_off")
            }
        case "return_off":
            if elapsed > 2.8 {
                guard mic.sending, !mic.receiving, mic.playback.snapshot.queued == 0,
                      lastCount == source.meter.detected else { fail("stale audio after pause"); return }
                evidence["silence_while_mic_on"] = true
                mic.setPlayback(true)
                advance("resume")
            }
        case "resume":
            if mic.receiving && source.meter.detected > lastCount + 25 {
                evidence["return_resumed"] = true
                lastCount = source.meter.detected
                source.injectConfigurationStop()
                advance("repairing")
            }
        case "repairing":
            if mic.active && !mic.sending && !mic.receiving && mic.playback.snapshot.queued == 0 {
                evidence["media_gated_while_repairing"] = true
            }
            if mic.receiving && mic.sending && source.meter.detected > lastCount + 5 {
                let path = file.deletingLastPathComponent().appendingPathComponent("diagnostics.json")
                if let data = try? Data(contentsOf: path),
                   let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let audio = d["audio"] as? [String: Any], let issue = audio["last_issue"] as? [String: Any] {
                    evidence["recovered_same_wire"] = (d["reconnect_count"] as? Int) == 0 &&
                        (audio["recovery_count"] as? Int) == 2 && (d["peer_ready"] as? Bool) == true
                    evidence["identified_stopped_graph"] = (issue["event"] as? String) == "engine_stopped" &&
                        issue["running"] as? Bool == false && issue["same_route"] as? Bool == true &&
                        (issue["tap_count"] as? Int ?? 0) > 0
                }
                evidence["live_graph_repair_ms"] = Int(elapsed * 1000)
                evidence["only_current_engine_notification"] = source.deliveredNotifications == 1
                evidence["live_graph_repaired"] = source.starts == 3 && source.running && elapsed < 5
                postInterruption(entering: "other_media")
            }
        case "other_media":
            if elapsed > 0.4 {
                guard pauseChecks("speaker_pause") else { fail("audio not suspended"); return }
                evidence["interruption_no_audio"] = true
            }
            if elapsed > 3.2 {
                NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
                advance("other_media_ended")
            }
        case "other_media_ended":
            if mic.sending && mic.receiving && source.meter.detected > lastCount + 10 {
                evidence["interruption_resumed"] = source.starts == 4 && source.running && elapsed < 5
                evidence["interruption_resume_ms"] = Int(elapsed * 1000)
                lastCount = source.meter.detected
                mic.simulateNetworkLoss()
                evidence["queue_flushed_on_disconnect"] = !mic.sending && !mic.receiving && mic.playback.snapshot.queued == 0
                advance("reconnect")
            }
        case "reconnect":
            if mic.sending && mic.receiving && source.meter.detected > lastCount + 35 {
                evidence["reconnected"] = true
                mic.mainButton()
                lastCount = source.meter.detected
                advance("phone_stop")
            }
        case "phone_stop":
            if elapsed > 2.2 {
                guard !mic.active && !mic.sending && !mic.receiving && !source.running &&
                    mic.playback.snapshot.queued == 0 && lastCount == source.meter.detected else { fail("stop did not hold"); return }
                let path = file.deletingLastPathComponent().appendingPathComponent("diagnostics.json")
                if let data = try? Data(contentsOf: path),
                   let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let before = d["before_stop"] as? [String: Any] {
                    evidence["kept_pre_stop_state"] = d["stop_cause"] as? String == "user_stop" &&
                        d["voice_processing"] as? Bool == false && before["voice_processing"] as? Bool == true &&
                        before["running"] as? Bool == true && before["sending"] as? Bool == true &&
                        (before["return_decoded"] as? Int ?? 0) > 0 &&
                        (before["tap_count"] as? Int ?? 0) > 0 && (before["reconnect_count"] as? Int ?? 0) > 0
                }
                evidence["stop_held"] = true
                source.playbackMode = .headphones
                mic.mainButton()
                advance("new_session")
            }
        case "new_session":
            if mic.sending && !mic.receiving {
                evidence["second_session_mic_only"] = true
                if mic.gain == .original && mic.headphoneLabel?.contains("HFP") == true {
                    mic.setGain(.clear)
                    evidence["headphone_gain_selected"] = mic.gain == .clear && mic.playback.gain == .clear
                }
            }
            if mic.receiving && source.meter.detected > lastCount + 18 {
                evidence["headphones_ok"] = source.playbackMode == .headphones &&
                    mic.returnStatus.contains("HFP") && mic.playback.reference.correctedBlocks == 0 && mic.playback.gain == .clear
            }
            if mic.receiving && source.meter.detected > lastCount + 45 {
                postInterruption(entering: "headset_pause")
            }
        case "headset_pause":
            if elapsed > 3.25 {
                guard pauseChecks("headset_pause") else { fail("stale headset playback"); return }
                NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
                advance("headset_resuming")
            }
        case "headset_resuming":
            if mic.sending && mic.receiving && source.meter.detected > lastCount + 8 &&
                evidence["headset_resume_ms"] == nil {
                evidence["headset_auto_resume"] = mic.gain == .clear && mic.playback.gain == .clear && mic.returnStatus.contains("HFP")
                evidence["headset_resume_ms"] = Int(elapsed * 1000)
            }
            if !mic.active && mic.status == "Mac 已停止接收" {
                evidence["mac_stop_seen"] = true
                lastCount = source.meter.detected
                advance("mac_stopped")
            }
        case "mac_stopped":
            if elapsed > 1.4 {
                evidence["no_audio_after_stop"] = source.meter.detected == lastCount && !source.running &&
                    mic.playback.snapshot.queued == 0
                mic.mainButton()
                advance("unplug")
            }
        case "unplug":
            if mic.active && source.running {
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
                advance("unplugged")
            }
        case "unplugged":
            if elapsed > 2.0 {
                let path = file.deletingLastPathComponent().appendingPathComponent("diagnostics.json")
                if let data = try? Data(contentsOf: path),
                   let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    evidence["route_cause_visible"] = d["stop_cause"] as? String == "route_disconnected" &&
                        d["reconnect_count"] as? Int == 0 && d["last_disconnect"] == nil && d["before_stop"] != nil
                }
                evidence["route_loss_stopped"] = !mic.active && !source.running && !mic.receiving && !mic.sending &&
                    mic.playback.snapshot.queued == 0 && mic.status.contains("设备已切换")
                let flags = ["headset_auto_resume", "interruption_no_audio", "interruption_resumed", "headphone_gain_selected",
                             "only_current_engine_notification", "lifecycle_ok", "startup_recovered", "live_graph_repaired", "media_gated_while_repairing",
                             "kept_pre_stop_state", "route_cause_visible", "recovered_same_wire", "identified_stopped_graph", "route_loss_stopped", "safe_routes", "speaker_default_start_idle", "duplex_started", "foreground_resumed",
                             "acoustic_path", "headphones_ok",
                             "silence_while_mic_on", "return_resumed", "queue_flushed_on_disconnect", "reconnected",
                             "stop_held", "second_session_mic_only", "mac_stop_seen", "no_audio_after_stop"]
                evidence["passed"] = flags.allSatisfy { evidence[$0] as? Bool == true } &&
                    source.renderErrors == 0 && source.meter.replyOnly && source.backgroundReplies > 2
                timer?.invalidate()
                advance("complete")
            }
        default: break
        }
        snapshot()
    }
}

@main struct FixturePad: App {
    @StateObject var scenario = PadScenario()
    var body: some Scene {
        WindowGroup {
            #if PAIRING_SIMULATOR
            if CommandLine.arguments.contains("--ui") {
                PhoneView(mic: scenario.mic)
            } else if CommandLine.arguments.contains("--terminal") {
                PhoneView(mic: scenario.mic).task { await scenario.terminalRun() }
            } else if let flag = CommandLine.arguments.first(where: { $0.hasPrefix("--cold-") }),
               let phase = Int(flag.dropFirst(7)) {
                Text("正在验证模拟器重开").task { await PairingPadCheck.cold(phase) }
            } else if CommandLine.arguments.contains("--synthetic-pairing") {
                Text("正在验证模拟器测试配对").task { await PairingPadCheck.run() }
            } else {
                PhoneView(mic: scenario.mic).onAppear { scenario.run() }
            }
            #else
            PhoneView(mic: scenario.mic).onAppear { scenario.run() }
            #endif
        }
    }
}
#endif
