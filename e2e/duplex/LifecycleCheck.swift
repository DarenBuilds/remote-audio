#if DUPLEX_SCENARIO && targetEnvironment(simulator)
import AVFoundation
import Foundation

// No microphone, no audio session and no network. Drive the shipping call
// monitor with exact times and synthetic callback buffers, including races.
private final class ScriptedAudio: PhoneAudio {
    var route = CallRoute([.builtInMic], [.builtInSpeaker])
    var configurationChanged: (() -> Void)?
    var plans: [AudioPlan] = []
    var running = false
    var simulateBypass = false
    var startErrors = 0
    var denied = 0
    var activations = 0
    func reactivate() throws {
        activations += 1
        if denied > 0 { denied -= 1; throw MicError.message("busy") }
    }
    var stops = 0
    var graphDisposals = 0
    var input: ((AVAudioPCMBuffer) -> Void)?
    var details: [String: Any] { ["synthetic": true] }
    var voiceProcessing: Bool { running && !simulateBypass && plans.last != .microphone }
    var playbackMode: PlaybackMode {
        DeviceAudio.mode(inputs: route.inputs, outputs: route.outputs, processing: voiceProcessing,
                         playerReady: running && plans.last != .microphone)
    }
    func requestPermission(_ completion: @escaping (Bool) -> Void) { completion(true) }
    func start(plan: AudioPlan, output: HeadphoneBuffer, input: @escaping (AVAudioPCMBuffer) -> Void) throws {
        plans.append(plan)
        if startErrors > 0 {
            startErrors -= 1
            throw NSError(domain: "Synthetic", code: -113)
        }
        running = true
        self.input = input
    }
    func discardGraph() {
        running = false
        input = nil
        graphDisposals += 1
    }
    func stop() { discardGraph(); stops += 1 }
}

private final class Rig {
    final class Clock { var time = 100.0 }
    let audio = ScriptedAudio()
    let player = HeadphoneBuffer()
    let time = Clock()
    lazy var supervisor = CallAudio(device: audio, output: player, automatic: false, clock: { [time] in time.time })
    var reason: String? { (supervisor.diagnostics["last_issue"] as? [String: Any])?["event"] as? String }
    var render = true
    func step(_ delta: Double = 0.16, taps: Int = 0) {
        time.time += delta
        for index in 0..<taps {
            audio.input?(TestSignal.block(0, offset: index * 960))
        }
        if render && audio.running && audio.plans.last != .microphone {
            var scratch = [Float](repeating: 0, count: 128)
            for _ in 0..<2 { _ = player.render(&scratch, frames: 128, now: time.time) }
        }
        supervisor.poll()
    }
    func begin() {
        supervisor.start()
        step(taps: 2)
    }
    func breakEngine() {
        audio.running = false
        audio.configurationChanged?()
        step(0.30)
    }
}

enum LifecycleCheck {
    static func run() -> [String: Bool] {
        var checks: [String: Bool] = [:]
        do {
            let r = Rig()
            checks["idle"] = !r.supervisor.active && r.audio.plans.isEmpty && !r.audio.running
            r.supervisor.start()
            r.step()
            checks["running_without_frames_not_ready"] = r.audio.running && !r.supervisor.ready
            r.step(taps: 1)
            checks["single_callback_not_ready"] = !r.supervisor.ready
            r.step(taps: 1)
            checks["two_silent_buffers_confirm_input"] = r.supervisor.ready && r.supervisor.mode == .speaker
            let stale = r.audio.configurationChanged
            let retired = r.audio.input
            r.breakEngine()
            checks["engine_fault_detected"] = r.reason == "engine_stopped" && r.supervisor.active &&
                !r.supervisor.ready && r.audio.graphDisposals == 1
            r.step(0.3)
            retired?(TestSignal.block(0, offset: 0))
            retired?(TestSignal.block(0, offset: 960))
            r.step()
            checks["old_graph_cannot_confirm_input"] = !r.supervisor.ready
            r.step(taps: 2)
            stale?()
            checks["rebuilt_and_stale_notification_ignored"] = r.supervisor.ready && r.audio.plans == [.engine, .engine]
            r.supervisor.stop()
            r.step(30)
            checks["manual_stop_no_rearm"] = !r.supervisor.active && !r.audio.running && r.audio.stops == 1
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.route = CallRoute([], [])
            r.supervisor.routeChanged(.routeConfigurationChange)
            checks["missing_builtin_temporarily_gated"] = r.supervisor.active && !r.supervisor.ready
            r.audio.route = CallRoute([.builtInMic], [.builtInSpeaker], identity: ["system-reassigned"])
            r.step(0.30, taps: 2)
            r.supervisor.routeChanged(.newDeviceAvailable)
            checks["same_builtin_restored"] = r.supervisor.ready && r.audio.plans.count == 1
            r.audio.route = CallRoute([.headsetMic], [.headphones])
            r.step()
            checks["new_route_stops"] = !r.supervisor.active && r.reason == "route_changed"
        }
        do {
            let r = Rig()
            r.audio.route = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["A"])
            r.begin()
            let headset = r.supervisor.mode == .headphones
            r.audio.route = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["B"])
            r.supervisor.routeChanged(.newDeviceAvailable)
            checks["different_headset_same_port_type_stops"] = headset && !r.supervisor.active
        }
        do {
            let r = Rig()
            r.audio.route = CallRoute([.headsetMic], [.headphones])
            r.begin()
            r.audio.route = CallRoute([.builtInMic], [.builtInSpeaker])
            r.supervisor.routeChanged(.oldDeviceUnavailable)
            r.step(2)
            checks["unplug_never_plays_speaker"] = !r.supervisor.active && r.reason == "route_disconnected" &&
                r.audio.plans.count == 1 && r.supervisor.mode == .off
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.running = false
            r.audio.configurationChanged?()
            r.audio.running = true
            r.step(0.15, taps: 2)
            checks["transient_stop_self_heals"] = r.supervisor.ready && r.supervisor.repairs == 0
            r.breakEngine()
            r.supervisor.stop()
            r.step(1)
            checks["stop_cancels_pending_repair"] = !r.supervisor.active && !r.audio.running && r.audio.plans.count == 1
        }
        do {
            let r = Rig()
            r.begin()
            r.supervisor.interruption(began: false)
            checks["stale_interruption_end_ignored"] = r.supervisor.ready
            r.supervisor.interruption(began: true)
            r.supervisor.interruption(began: false)
            r.step(5)
            checks["missing_resume_permission_stops"] = !r.audio.running && r.reason == "resume_not_allowed"
            r.begin()
            r.supervisor.mediaReset(lost: false)
            checks["media_reset_stops"] = !r.supervisor.active && r.reason == "media_services_reset"
            r.begin()
            r.supervisor.mediaReset(lost: true)
            checks["media_services_lost_stops"] = !r.supervisor.active && r.reason == "media_services_lost"
        }
        do {
            let r = Rig()
            r.supervisor.start()
            r.step(1.3)
            checks["startup_without_taps_flagged"] = r.reason == "no_input_callback" && !r.supervisor.ready
            r.step(0.20)
            r.step(0.30)
            r.step(taps: 3)
            checks["silent_input_can_recover"] = r.supervisor.ready && r.supervisor.repairs == 1
            r.step(1.5)
            checks["running_stalled_input_gates"] = !r.supervisor.ready && r.reason == "input_stalled"
            r.step(0.2)
            r.step(0.3)
            r.step(taps: 3)
            checks["voice_unit_plan_on_second_fault"] = r.audio.plans == [.engine, .engine, .voiceUnit] &&
                r.supervisor.ready && r.supervisor.mode == .speaker
            r.audio.simulateBypass = true
            r.step(taps: 2)
            let blocked = r.supervisor.mode == .off && !r.supervisor.ready
            r.step(0.4, taps: 2)
            r.step(0.3)
            r.step(taps: 3)
            checks["bypass_never_enables_unprotected_speaker"] = blocked && !r.supervisor.ready &&
                !r.audio.plans.contains(.microphone) && !r.supervisor.mode.permitsAudio
            r.step(0.70)
            r.step(0.4, taps: 2)
            checks["no_silent_downgrade_after_duplex_failure"] = !r.supervisor.active &&
                !r.audio.plans.contains(.microphone) && !r.audio.running
        }
        do {
            let r = Rig()
            r.render = false
            r.begin()
            checks["live_mic_with_no_output_not_ready"] = !r.supervisor.ready
            r.step(1.3, taps: 2)
            checks["missing_player_detected"] = r.reason == "no_output_callback"
            r.step(0.2, taps: 2)
            r.step(0.3)
            r.render = true
            r.step(taps: 2)
            checks["player_rebuilt_before_ready"] = r.supervisor.ready && r.supervisor.repairs == 1
            r.render = false
            r.step(1.3, taps: 2)
            checks["stalled_player_closes_both_gates"] = !r.supervisor.ready && r.reason == "output_stalled"
            r.supervisor.stop()
        }
        do {
            let r = Rig()
            r.supervisor.requirePlayback(false)
            r.audio.startErrors = 3
            r.begin()
            for _ in 0..<5 { r.step(0.3, taps: 2) }
            checks["only_explicit_one_way_can_use_input_only"] = r.audio.plans.last == .microphone && r.supervisor.ready
            r.supervisor.requirePlayback(true)
            r.step(taps: 2)
            checks["switch_back_rebuilds_player"] = r.supervisor.mode == .speaker && r.audio.plans.last == .engine
            r.supervisor.stop()
        }
        do {
            let r = Rig()
            r.audio.startErrors = 99
            r.begin()
            for _ in 0..<30 { r.step(0.3) }
            checks["bounded_start_errors"] = r.audio.plans == [.engine, .engine, .voiceUnit, .voiceUnit] &&
                !r.supervisor.active && !r.audio.running && r.reason == "start_failed"
            let last = r.supervisor.diagnostics["last_issue"] as? [String: Any]
            let final = (r.supervisor.diagnostics["events"] as? [[String: Any]])?.last
            checks["last_error_separate_from_stop_decision"] = last?["error_code"] as? Int == -113 &&
                final?["event"] as? String == "recovery_exhausted"
            let events = r.supervisor.diagnostics["events"] as? [[String: Any]] ?? []
            checks["startup_osstatus_retained"] = events.contains { $0["error_code"] as? Int == -113 }
        }
        do {
            let r = Rig()
            r.audio.route = CallRoute([], [])
            r.supervisor.start()
            r.step(1.4)
            checks["no_device_does_not_loop"] = !r.supervisor.active && r.reason == "route_incomplete"
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.route = CallRoute([], [])
            r.step()
            r.audio.route = CallRoute([.builtInMic], [.airPlay])
            r.step(0.12)
            checks["missing_then_external_never_restored"] = !r.supervisor.active && r.audio.plans.count == 1
        }
        do {
            let r = Rig()
            r.begin()
            r.supervisor.routeChanged(.oldDeviceUnavailable, previous: r.audio.route)
            checks["confirmed_builtin_refresh_stays_ready"] = r.supervisor.active && r.supervisor.ready
            r.supervisor.routeChanged(.oldDeviceUnavailable, previous: CallRoute([.headsetMic], [.headphones]))
            checks["prior_headset_even_if_now_internal_stops"] = !r.supervisor.active && r.reason == "route_disconnected"
            r.begin()
            r.supervisor.routeChanged(.oldDeviceUnavailable)
            checks["unknown_previous_unplug_stops"] = !r.supervisor.active && r.reason == "route_disconnected"
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.route = CallRoute([], [.builtInSpeaker])
            r.step()
            r.step(1.35)
            let gated = !r.supervisor.ready && r.supervisor.active && !r.audio.running
            r.step(0.30)
            r.audio.route = CallRoute([.builtInMic], [.builtInSpeaker])
            r.step(taps: 3)
            checks["prolonged_builtin_loss_reactivated"] = gated && r.supervisor.ready &&
                r.supervisor.mode == .speaker && r.audio.plans == [.engine, .engine]
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.route = CallRoute([], [])
            r.step()
            for _ in 0..<20 { r.step(0.30) }
            checks["permanent_builtin_loss_is_bounded"] = !r.supervisor.active &&
                r.audio.plans == [.engine, .engine] && r.reason == "route_incomplete"
        }
        do {
            let r = Rig()
            r.begin()
            let retired = r.audio.input
            r.supervisor.interruption(began: true)
            r.step(20)
            retired?(TestSignal.block(TestSignal.microphone, offset: 0))
            checks["interruption_closes_graph_and_remains_silent"] = r.supervisor.paused &&
                r.supervisor.active && !r.supervisor.ready && !r.audio.running && r.audio.activations == 0
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(0.35)
            checks["resume_requires_fresh_taps"] = !r.supervisor.ready && r.audio.activations == 1 && r.audio.running
            r.step(taps: 2)
            checks["same_speaker_resumes_with_permission"] = r.supervisor.ready &&
                r.supervisor.mode == .speaker && r.audio.plans.count == 2
            r.supervisor.interruption(began: true)
            r.supervisor.stop()
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(1)
            checks["user_stop_defeats_late_resume"] = !r.supervisor.active && !r.audio.running && r.audio.plans.count == 2
        }
        do {
            let r = Rig()
            r.begin()
            r.supervisor.interruption(began: true)
            r.step(46)
            r.supervisor.interruption(began: false, shouldResume: true)
            checks["interruption_deadline"] = !r.supervisor.active && r.reason == "interruption_timeout" && r.audio.activations == 0
        }
        for reason: UInt in [2, 4, 5, 777] {
            let r = Rig()
            r.begin()
            r.supervisor.interruption(began: true, reason: reason)
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(2)
            checks["hard_interruption_" + String(reason)] = !r.supervisor.active && r.audio.activations == 0
        }
        do {
            let r = Rig()
            let hfp = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["in:A", "out:A"])
            let media = CallRoute([.builtInMic], [.bluetoothA2DP], identity: ["in:B", "out:B"])
            r.audio.route = hfp
            r.begin()
            checks["bt_profile_visible_and_preference_isolated"] = hfp.headphoneOutput &&
                hfp.outputLabel.contains("HFP") && media.outputLabel.contains("A2DP") &&
                hfp.gainPreference != nil && hfp.gainPreference != media.gainPreference &&
                CallRoute([.builtInMic], [.headphones]).gainPreference == nil &&
                !CallRoute([.builtInMic], [.builtInSpeaker]).headphoneOutput
            r.audio.route = media
            r.supervisor.routeChanged(.oldDeviceUnavailable, previous: hfp)
            r.step(0.5)
            checks["bluetooth_profile_renegotiation_has_no_mic"] = r.supervisor.paused && !r.audio.running
            r.step(12.0)
            checks["media_keeps_profile_without_reactivation"] = r.supervisor.paused && !r.audio.running &&
                r.audio.activations == 0 && r.audio.plans.count == 1 && r.supervisor.mode == .off
            r.audio.route = hfp
            r.step()
            r.step(taps: 2)
            checks["same_bluetooth_profile_can_recover"] = r.supervisor.ready && r.supervisor.mode == .headphones
            r.supervisor.interruption(began: true)
            r.audio.route = media
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(0.5)
            r.step(3.1)
            checks["never_cross_from_headset_to_tablet_mic"] = !r.supervisor.active &&
                r.reason == "resume_route_changed" && r.audio.plans.count == 2
        }
        do {
            let r = Rig()
            r.audio.route = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["in:A", "out:A"])
            r.begin()
            r.supervisor.interruption(began: true)
            r.audio.route = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["in:B", "out:B"])
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(0.4)
            checks["new_bluetooth_uid_never_resumes"] = !r.supervisor.active && r.audio.plans.count == 1
        }
        do {
            let r = Rig()
            let headset = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["in:A", "out:A"])
            r.audio.route = headset
            r.begin()
            r.supervisor.routeChanged(.oldDeviceUnavailable, previous: headset)
            checks["delayed_bt_route_notification_gates"] = r.supervisor.paused && !r.audio.running
            r.step(0.45)
            r.step(taps: 2)
            checks["identical_bt_after_notification_recovers"] = r.supervisor.ready && r.audio.activations == 1
            r.audio.route = CallRoute([.builtInMic], [.bluetoothA2DP], identity: ["in:B", "out:B"])
            r.step()
            r.step(46)
            checks["media_profile_timeout_stops"] = !r.supervisor.active && r.reason == "interruption_timeout" &&
                r.audio.activations == 1 && r.audio.plans.count == 2
        }
        do {
            let r = Rig()
            r.audio.route = CallRoute([.bluetoothHFP], [.bluetoothHFP], identity: ["in:", "out:"])
            r.begin()
            r.supervisor.interruption(began: true)
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(0.5)
            checks["unknown_bt_identity_stays_stopped"] = !r.supervisor.active && r.audio.activations == 0
        }
        do {
            let r = Rig()
            let jack = CallRoute([.headsetMic], [.headphones], identity: ["in:jack", "out:jack"])
            r.audio.route = jack
            r.begin()
            r.supervisor.interruption(began: true)
            r.supervisor.routeChanged(.oldDeviceUnavailable, previous: jack)
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(0.5)
            checks["unplug_while_paused_does_not_resume_wired"] = !r.supervisor.active && r.audio.activations == 0
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.denied = 100
            r.supervisor.interruption(began: true)
            r.supervisor.interruption(began: false, shouldResume: true)
            for _ in 0..<20 { r.step(0.5) }
            checks["bounded_denied_reactivation"] = r.audio.activations == 3 &&
                !r.supervisor.active && !r.audio.running && r.reason == "reactivation_denied"
        }
        do {
            let r = Rig()
            r.begin()
            r.audio.denied = 1
            r.supervisor.interruption(began: true)
            r.supervisor.interruption(began: false, shouldResume: true)
            r.step(0.4)
            r.step(1.2)
            r.step(taps: 3)
            checks["busy_then_available_recovers"] = r.supervisor.ready && r.audio.activations == 2
            for _ in 0..<6 {
                r.supervisor.interruption(began: true)
                r.supervisor.interruption(began: false, shouldResume: true)
                r.step(0.4)
                r.step(taps: 2)
            }
            checks["interruption_storm_is_bounded"] = !r.supervisor.active && r.reason == "interruption_limit"
        }
        // Exercise the real fallback output callback with a synthetic buffer.
        // Never initialize an audio component or start physical I/O.
        do {
            let output = HeadphoneBuffer()
            output.prepareForCall(speaker: true)
            let io = try CallVoiceUnit(output: output, input: { _ in })
            let signal = TestSignal.block(TestSignal.assistant, offset: 0, frames: 1024)
            let data = PCMEncoder().encode(signal)!.data
            for _ in 0..<4 { output.enqueue(data, now: 10) }
            let blank = TestSignal.block(0, offset: 0, frames: 1024)
            let n = io.render(blank.mutableAudioBufferList, frames: 1024, now: 10.02)
            var meter = SignalMeter()
            meter.add(blank)
            checks["voice_unit_buffer_renders_only_reply"] = n == 1024 && meter.reply > 0.15 && meter.mic < 0.001 &&
                !io.running && !io.processing
            output.flush()
            let quiet = io.render(blank.mutableAudioBufferList, frames: 1024, now: 10.03)
            let samples = UnsafeBufferPointer(start: blank.floatChannelData![0], count: 1024)
            checks["voice_unit_flush_zeroes_output"] = quiet == 0 && samples.allSatisfy { $0 == 0 }
        } catch { checks["voice_unit_buffer_creation"] = false }
        return checks
    }
}
#endif
