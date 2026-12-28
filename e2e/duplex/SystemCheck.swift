#if DUPLEX_TESTS && PAIRING_ISOLATED
import AVFoundation
import CoreAudio
import AppKit

// The fake replaces only the HAL mix provider. Synthetic simultaneous sources
// flow through the shipping TapPump, wire, decoder and playback ring.
private final class SyntheticMix: AssistantCapture {
    final class Fixture {
        var frequencies: [Double] = []
        var starts = 0, stops = 0, inUse = 0, maxInUse = 0
        var deny = false
        var last: SyntheticMix?
        var invalidRequest = false
    }
    let fixture: Fixture
    var running = false
    var timer: DispatchSourceTimer?
    var pump: TapPump?
    var offset = 0
    var report: ((CaptureEvent) -> Void)?
    init(_ fixture: Fixture) { self.fixture = fixture }

    func start(_ scope: AssistantApp, silenceLocal: Bool, report: @escaping (CaptureEvent) -> Void) {
        guard scope == .wholeMac && silenceLocal else {
            fixture.invalidRequest = true
            report(.failed("scope"))
            return
        }
        if fixture.deny { report(.failed("请检查系统音频录制权限。")); return }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                   channels: 2, interleaved: true)!
        do { pump = try TapPump(format: format, report: report) }
        catch { report(.failed("format")); return }
        fixture.starts += 1
        fixture.inUse += 1
        fixture.maxInUse = max(fixture.inUse, fixture.maxInUse)
        running = true
        fixture.last = self
        self.report = report
        report(.binding(.systemMix))
        report(.preparing(0))
        report(.started)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960)!
            buffer.frameLength = 960
            let p = buffer.floatChannelData![0]
            for i in 0..<960 {
                // Independent left-only and right-only clients. A duplicate
                // mono source would miss a dropped channel in the system mix.
                var left = 0.0, right = 0.0
                for f in self.fixture.frequencies {
                    let tone = sin(2 * .pi * f * Double(self.offset+i) / 48000) * 0.24
                    if f == MixMeter.appA { left += tone }
                    else if f == MixMeter.appB { right += tone }
                    else { left += tone; right += tone }
                }
                p[2*i] = Float(left)
                p[2*i+1] = Float(right)
            }
            self.offset += 960
            self.pump?.submit(buffer.audioBufferList, stamp: ProcessInfo.processInfo.systemUptime)
        }
        self.timer = timer
        timer.resume()
    }

    func stopReporting(_ completion: @escaping (Bool) -> Void) {
        timer?.cancel(); timer = nil
        pump?.cancel(); pump = nil
        if running { fixture.inUse -= 1; fixture.stops += 1 }
        running = false
        completion(true)
    }
}

private struct MixMeter {
    static let appA = TestSignal.assistant, appB = TestSignal.unrelated, alert = 1763.0
    var appA = 0, appB = 0, alert = 0, simultaneous = 0, leaked = 0
    mutating func add(_ x: [Float]) {
        func detect(_ f: Double) -> Bool {
            var a = 0.0, b = 0.0
            for (i,x) in x.enumerated() {
                let phase = Double(i)*2.0*Double.pi/48000.0*f
                a += Double(x)*cos(phase)
                b += Double(x)*sin(phase)
            }
            return 2.0*hypot(a,b)/Double(x.count) > 0.04
        }
        let first = detect(Self.appA), second = detect(Self.appB)
        if first { appA += 1 }
        if second { appB += 1 }
        if first && second { simultaneous += 1 }
        if detect(Self.alert) { alert += 1 }
        if detect(TestSignal.microphone) { leaked += 1 }
    }
}

@main enum SystemCheck {
    @MainActor static func main() throws {
        guard #available(macOS 14.2, *) else { exit(81) }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        var checks = [String: Bool]()
        func check(_ name: String, _ value: Bool) {
            precondition(checks[name] == nil)
            checks[name] = value
            print(value ? "PASS" : "FAIL", name)
            fflush(stdout)
        }
        let main = SystemAudio.Endpoint(id: 12, uid: "built-in", transport: kAudioDeviceTransportTypeBuiltIn,
                                         alive: true, hasOutput: true)
        let alerts = SystemAudio.Endpoint(id: 13, uid: "alert-device", transport: kAudioDeviceTransportTypeUSB,
                                          alive: true, hasOutput: true)
        func plan(_ excluded: [UInt32] = [49], mainOutput: SystemAudio.Endpoint = main,
                  alertOutput: SystemAudio.Endpoint = alerts) -> SystemAudio.Plan {
            .init(main: mainOutput, alerts: alertOutput, bridge: 31, owner: 49, excluded: excluded)
        }
        let target = TapTarget(output: 12, uid: "built-in", objects: [49], system: plan())
        let actual = try AssistantTap.description(for: target, silenceLocal: true)
        check("true_stereo_global_tap_not_bound_to_one_device", actual.isExclusive && actual.isMixdown &&
              !actual.isMono && actual.deviceUID == nil && actual.stream == nil && plan().main != plan().alerts)
        check("excluded_verified_writer_and_private_muting", actual.processes == [49] &&
              actual.muteBehavior == .mutedWhenTapped && actual.isPrivate && AssistantTap.confirmsIsolation(actual, target: target))
        check("notification_on_primary_also_supported", plan(alertOutput: main).valid)
        check("no_unmuted_system_tap", (try? AssistantTap.description(for: target)) == nil)
        check("no_empty_or_wrong_exclusions", !plan([]).valid && !plan([7]).valid && !plan([0,49]).valid && !plan([49,49]).valid)
        check("exclude_companion_bridges", plan([49,50,51]).valid &&
              SystemAudio.bridgeBundle("cc.skylance.remotemicrophone.mac") &&
              SystemAudio.bridgeBundle("org.example.remoteaudio.mac") &&
              !SystemAudio.bridgeBundle("org.example.remoteaudio.mac.fake"))
        let invalid = SystemAudio.Endpoint(id: 31, uid: SystemAudio.loopUID, transport: kAudioDeviceTransportTypeVirtual,
                                           alive: true, hasOutput: true)
        check("bridge_never_primary_or_alert_target", !plan(mainOutput: invalid).valid && !plan(alertOutput: invalid).valid)
        actual.muteBehavior = .unmuted
        check("reject_unmuted_after_install", !AssistantTap.confirmsIsolation(actual, target: target))
        actual.muteBehavior = .mutedWhenTapped
        actual.processes = [42]
        check("reject_exclusion_drift", !AssistantTap.confirmsIsolation(actual, target: target))
        actual.processes = [49]
        actual.isPrivate = false
        check("reject_public_reader", !AssistantTap.confirmsIsolation(actual, target: target))
        actual.isPrivate = true
        actual.isExclusive = false
        check("never_interchange_inclusion_and_exclusion", !AssistantTap.confirmsIsolation(actual, target: target))
        check("no_inherited_app_scope", (try? TapTarget.resolve(.wholeMac, automatic: false)) == nil)
        check("global_input_all_remote", SystemAudio.classify([1,1], remote: 1, original: 2) == .remote)
        check("global_input_no_active_reader", SystemAudio.classify([], remote: 1, original: 2) == .idle)
        check("global_input_mixed_and_pinned", SystemAudio.classify([1,2], remote: 1, original: 2) == .other &&
              SystemAudio.classify([3], remote: 1, original: 2) == .other)
        check("global_input_unknown_fails_closed", SystemAudio.classify(nil, remote:1, original:2) == .unknown &&
              SystemAudio.classify([0], remote:1, original:2) == .unknown)
        let path = "/System/Library/PrivateFrameworks/Test.framework/corespeechd"
        check("only_empty_verified_os_service_ignored", SystemAudio.emptyServiceInput(bundle:"com.apple.test", path:path, runningOutput:0)
            && !SystemAudio.emptyServiceInput(bundle:"com.apple.test", path:"/tmp/corespeechd", runningOutput:0)
            && !SystemAudio.emptyServiceInput(bundle:"com.apple.test", path:path, runningOutput:1)
            && !SystemAudio.emptyServiceInput(bundle:"other", path:path, runningOutput:0))

        // Replay the live (anonymized) reader topology seen alongside a
        // build-14 call, and independent counterexamples. These are policy
        // checks only. The live call remained in the installed product.
        typealias Activity = SystemAudio.InputActivity
        func isolated(_ devices: [AudioDeviceID: Activity], selected: AudioDeviceID = 31,
                      original: AudioDeviceID? = 12) -> Bool {
            SystemAudio.isolated(remote:31, original:original, selected:selected, devices:devices)
        }
        let remoteOnly: [AudioDeviceID: Activity] = [12:.idle, 31:.running, 22:.outputOnly]
        var withTap = remoteOnly
        withTap[90] = .tapOnly
        let visibleMic = SystemAudio.classify([31,31], remote:31, original:12)
        func accepted(_ inputs: [AudioDeviceID: Activity], route: AssistantInputRoute = .remote) -> AssistantInputRoute {
            SystemAudio.validate(route, emptyReader:true, isolated:isolated(inputs))
        }
        check("opaque_reader_and_remote_hardware_proved", accepted(remoteOnly, route:visibleMic) == .remote)
        check("private_playback_tap_with_no_subdevices", accepted(withTap) == .remote)
        check("opaque_never_counts_as_mic_client", accepted(withTap,route:.idle) == .idle)
        check("opaque_requires_running_remote", accepted([12:.idle,31:.idle]) == .unknown)
        check("opaque_rejects_active_builtin", accepted([12:.running,31:.running]) == .unknown)
        check("opaque_rejects_unreadable_builtin", accepted([12:.unknown,31:.running]) == .unknown)
        check("opaque_rejects_second_input", accepted([12:.idle,31:.running,52:.running]) == .unknown)
        check("opaque_rejects_unverified_aggregate", accepted([12:.idle,31:.running,90:.unknown]) == .unknown)
        check("opaque_rejects_missing_origin", !isolated([31:.running]) && !isolated(remoteOnly,original:nil))
        check("opaque_rejects_missing_bridge", !isolated([12:.idle]) && !isolated([0:.idle,12:.idle,31:.running]))
        check("opaque_rejects_new_default", !isolated(remoteOnly,selected:12) && !isolated(remoteOnly,selected:0))
        check("visible_conflict_stays_conflict", accepted(remoteOnly,route:.other) == .other &&
              accepted(remoteOnly,route:.original) == .original && accepted(remoteOnly,route:.unknown) == .unknown)
        check("no_live_reader_when_devices_unknown", accepted([:],route:.idle) == .unknown)

        var pair = LocalFixture.pair
        pair.port = 55479
        let name = "system-only-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let mixed = SyntheticMix.Fixture()
        let controller = ReturnController { SyntheticMix(mixed) }
        let hardware = OfflineInputs()
        let old = CallApproval(pairing: pair.acknowledgement, origin: hardware.local.fingerprint,
                               assistant: AssistantApp.chatGPT.rawValue, slot: PairSlot.tablet.rawValue)
        let oldData = try JSONEncoder().encode(old)
        let oldKey = "voicebridge.oneTouch.primary", newKey = "voicebridge.systemCall.v1.primary"
        for key in [oldKey, newKey] {
            defaults.set(oldData, forKey:key)
            defaults.set(true, forKey:key + ".listen")
        }
        let sink = OfflineMicSink()
        let receiver = Receiver(pairing:pair, output:sink, assistant:controller, deviceList:{ [OfflineMicSink.device] },
            makeListener:LocalFixture.listener, allowPeer:LocalFixture.allow, diagnostics:false)
        let inputs = InputSwitch(hardware:hardware, remoteState:receiver.inputState)
        let guardProcess = OfflineGuard()
        var route: AssistantInputRoute? = .idle
        let inspect: (AssistantApp, AudioDeviceID, AudioDeviceID?) -> AssistantInputRoute = { app, remote, original in
            guard app == .wholeMac else { return .unknown }
            return hardware.read().current == remote ? (route ?? .remote) : .original
        }
        func makeCall() -> OneTouch {
            OneTouch(receiver:receiver, inputs:inputs, hardware:hardware, protector:guardProcess, defaults:defaults,
                     automatic:false, inspectInput:inspect)
        }
        var call = makeCall()
        var client: Client?
        var meter = MixMeter()
        func state() -> CallPresentation { CallPresentation.current(receiver,call,inputs) }
        func exercise(_ seconds: Double, until done: (() -> Bool)? = nil) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                client?.pump()
                _ = RunLoop.main.run(mode:.default, before:Date().addingTimeInterval(0.005))
                call.tick()
                if done?() == true { break }
            }
        }
        func begin(_ session: UUID = UUID(), sound: Double? = TestSignal.microphone, duplex: Bool = true,
                   strict: Bool = true, report: Bool = true) throws {
            client = try Client(pair, session:session, strict:strict, wantsDuplex:duplex)
            client?.volume = sound
            client?.reportReady = report
            client?.onRender = { data in meter.add(data) }
            exercise(1.0) { receiver.connected || client?.stopped == true }
        }
        func end() {
            client?.end()
            exercise(0.5)
            client = nil
        }
        var shown: [String] = []
        func labels() {
            let text = state()
            shown.append(contentsOf:[text.title,text.detail,text.button ?? ""])
        }
        check("previous_consent_cannot_expand_even_copied", controller.selected == .wholeMac && !call.enabled &&
              !receiver.active && mixed.starts == 0 && hardware.writes == 0)
        check("primary_button_before_authorization", state().button == "开始通话" && state().action == .authorize)
        labels()
        let consent = CallPresentation.perform(state().action, receiver:receiver,call:call,inputs:inputs,session:nil)!
        check("consent_covers_alerts_all_apps_privacy", consent.text.contains("所有应用") && consent.text.contains("通知") &&
              consent.text.contains("私人信息") && consent.text.contains("不保存录音"))
        check("cancel_does_nothing", !receiver.active && !call.listening && !call.enabled && hardware.writes == 0)
        call.enable(confirmedOrigin: hardware.local.fingerprint, confirmedApp:.chatGPT, confirmedPair:pair.acknowledgement)
        check("legacy_app_cannot_authorize_system", !call.enabled && !receiver.active)
        call.confirmSystem(.init(origin:consent.origin, pair:"different", slot:.tablet, text:""))
        call.confirmSystem(.init(origin:consent.origin, pair:consent.pair, slot:.phone, text:""))
        call.confirmSystem(.init(origin:"changed", pair:consent.pair, slot:.tablet, text:""))
        check("scope_pair_device_slot_bound", !call.enabled && !receiver.active)
        call.confirmSystem(consent)
        exercise(0.2)
        check("confirmed_standby_no_capture", call.enabled && call.listening && receiver.active &&
              state().title == "已就绪" && !controller.armed && hardware.writes == 0 && mixed.starts == 0)
        labels()
        let first = UUID()
        try begin(first,sound:nil)
        exercise(0.45)
        check("no_switch_on_hello", receiver.connected && !call.ownsInput && mixed.starts == 0)
        client?.volume = 0
        exercise(0.3)
        check("no_switch_on_silent_unproven_input", hardware.writes == 0 && mixed.starts == 0)
        controller.start()
        controller.start(automatic:true)
        controller.startSystem(UUID())
        check("no_manual_or_foreign_session_bypass", !controller.armed && mixed.starts == 0)
        client?.volume = TestSignal.microphone
        exercise(5.8) { call.terminal.ready }
        check("media_without_any_open_mic_client", call.terminal == .routed && call.ownsInput &&
              controller.localPlaybackSuppressed && call.observedInput == .idle && !controller.replyConfirmed)
        check("one_automatic_private_mix", mixed.inUse == 1 && mixed.starts == 1 && !mixed.invalidRequest &&
              hardware.writes == 1 && guardProcess.alive && controller.outputBinding == .systemMix)
        check("no_fake_music_before_first_signal", controller.frameCount == 0 && client?.decoded == 0)
        check("simple_call_state", state().title == "通话中" && state().button == "停止通话" && state().inCall)
        labels()
        let menu = InputMenuController(model:inputs,receiver:receiver,call:call,install:false) {}
        let activeMenu = menu.makeMenu()
        shown += activeMenu.items.map(\.title)
        check("call_menu_stop_available", activeMenu.items.contains { $0.title == "停止通话" && $0.isEnabled })
        mixed.frequencies = [MixMeter.appA]
        exercise(0.65)
        check("first_source_played", meter.appA > 8 && meter.appB == 0 && meter.alert == 0)
        route = .remote
        mixed.frequencies = [MixMeter.appA,MixMeter.appB]
        exercise(0.65)
        check("second_source_joins_mid_call", meter.appB > 8 && meter.simultaneous > 8 && mixed.starts == 1)
        mixed.frequencies = [MixMeter.appB]
        exercise(0.28)
        let prior = meter
        exercise(0.42)
        check("right_only_when_left_source_ends", meter.appB - prior.appB > 8 && meter.appA == prior.appA &&
              meter.simultaneous == prior.simultaneous && mixed.starts == 1)
        mixed.frequencies = [MixMeter.alert]
        exercise(0.16)
        mixed.frequencies = []
        exercise(1.1)
        check("short_notification_not_lost", meter.alert >= 2 && call.terminal == .played &&
              controller.replyConfirmed && call.observedInput == .remote)
        check("microphone_only_up_no_electronic_echo", meter.leaked == 0 && sink.meter.uplinkOnly)
        let oldCapture = mixed.last
        CallPresentation.perform(.stop, receiver:receiver, call:call, inputs:inputs, session:UUID())
        check("stale_menu_cannot_stop_current", receiver.connected && call.ownsInput)
        if let index = activeMenu.items.firstIndex(where:{ $0.title == "停止通话" }) {
            check("menu_session_identity", (activeMenu.items[index].representedObject as? UUID) == first &&
                  activeMenu.items[index].target === menu)
            activeMenu.performActionForItem(at:index)
            check("menu_action_synchronously_ends_call", !receiver.connected && !call.ownsInput && !controller.armed)
        }
        exercise(0.7)
        check("mac_stop_keeps_standby", client?.stopped == true && !receiver.connected && receiver.active &&
              !call.ownsInput && controller.playbackReleased == true && !guardProcess.alive && inputs.current == .local)
        oldCapture?.report?(.started)
        oldCapture?.report?(.failed("old"))
        check("stale_mix_callback_ignored", !controller.captureStarted && !controller.armed && controller.failure != "old")
        try begin(first)
        exercise(0.4)
        check("mac_stop_prevents_stale_retry", client?.stopped == true && !receiver.connected && mixed.starts == 1)
        end()

        try begin(duplex:false)
        exercise(1.4) { call.ownsInput }
        check("mic_only_never_opens_system_audio", call.ownsInput && !controller.armed && mixed.starts == 1 &&
              !receiver.terminalRequested && !controller.localPlaybackSuppressed)
        end()
        check("mic_only_stop_local", inputs.current == .local && !guardProcess.alive)
        try begin(strict:false)
        exercise(1.3)
        check("old_wire_has_no_system_authority", !receiver.terminalSupported && !controller.armed && mixed.starts == 1)
        end()
        try begin(report:false)
        exercise(1.35)
        check("listen_without_confirmed_player_stays_local", !call.ownsInput && !controller.armed && mixed.starts == 1)
        end()
        mixed.deny = true
        try begin()
        exercise(6.1) { !receiver.connected }
        exercise(0.3)
        check("denied_capture_keeps_original", receiver.callFailure == .outputFailure && !receiver.connected &&
              !call.ownsInput && inputs.current == .local && controller.failure != nil)
        labels()
        try PreviewRenderer.render("system-denied",receiver:receiver,menu:inputs,auto:call)
        end()
        mixed.deny = false
        route = .other
        try begin()
        exercise(8.5) { !receiver.connected }
        check("physical_mic_pinned_ends_safely", receiver.callFailure == .inputConflict && !receiver.connected &&
              !call.ownsInput && inputs.current == .local && controller.playbackReleased == true)
        try PreviewRenderer.render("system-conflict",receiver:receiver,menu:inputs,auto:call)
        labels()
        end()
        route = .remote
        mixed.frequencies = [MixMeter.appB]
        try begin()
        exercise(6.4) { call.terminal == .played }
        check("restart_after_denial_or_conflict", call.terminal == .played && controller.localPlaybackSuppressed)
        try PreviewRenderer.render("system-active",receiver:receiver,menu:inputs,auto:call)
        client?.player?.setEnabled(false)
        client?.wire.send(AudioKind.terminal,Data([1,0,0]))
        exercise(0.45)
        check("playback_withdrawal_takes_effect", !controller.armed && !controller.localPlaybackSuppressed &&
              !receiver.terminalRequested && controller.playbackReleased == true && call.ownsInput)
        client?.wire.send(AudioKind.terminal,Data([1,0,1]))
        client?.player?.setEnabled(true)
        exercise(6.4) { call.terminal == .played }
        check("fresh_play_request_recovers", call.terminal == .played && controller.localPlaybackSuppressed)
        let source = mixed.last
        source?.report?(.failed("Mac 的播放设备已改变，请重新开始通话。"))
        exercise(0.4)
        check("output_route_change_unwinds_input", !receiver.connected && inputs.current == .local &&
              !call.ownsInput && controller.playbackReleased == true && mixed.inUse == 0)
        end()
        guardProcess.delay = true
        try begin()
        exercise(6.0) { guardProcess.callback != nil }
        let late = guardProcess.callback
        end()
        let writes = hardware.writes
        late?(true)
        guardProcess.callback = nil
        guardProcess.delay = false
        check("stop_while_switching_no_late_write", late != nil && hardware.writes == writes &&
              !receiver.connected && !guardProcess.alive && mixed.inUse == 0 && inputs.current == .local)
        try begin()
        exercise(6.2) { call.terminal.ready }
        let session = receiver.callID
        CallPresentation.perform(.stop,receiver:receiver,call:call,inputs:inputs,session:session)
        exercise(0.6)
        check("mac_button_stops_both", session != nil && client?.stopped == true && !call.ownsInput &&
              !receiver.connected && !controller.localPlaybackSuppressed && receiver.active)
        end()
        check("simple_window_and_menu_labels", !shown.contains { t in
            ["BlackHole","回传","接收","ChatGPT","Codex","助手","回声消除","Skydive"].contains(where:t.contains) })
        check("no_parallel_reader", mixed.maxInUse == 1 && !mixed.invalidRequest && mixed.starts == mixed.stops)
        call.shutdown()
        call = makeCall()
        exercise(0.3)
        check("relaunch_standby_not_recording", call.enabled && receiver.active && !controller.armed && !sink.active)
        try begin()
        exercise(6.0) { call.terminal == .played }
        let beforeRevoke = mixed.last
        check("prior_approval_only_reopens_after_fresh_audio", call.ownsInput && controller.localPlaybackSuppressed &&
              receiver.connected && mixed.inUse == 1 && call.terminal == .played)
        call.disable()
        exercise(0.5)
        check("revoke_during_live_session_restores_both", !call.enabled && !call.ownsInput && !guardProcess.alive &&
              !receiver.connected && !receiver.active && !sink.active && mixed.inUse == 0 &&
              inputs.current == .local && controller.playbackReleased == true && client?.stopped == true)
        beforeRevoke?.report?(.started)
        call.listen(true)
        exercise(0.35)
        check("revocation_survives_stale_event_and_resume", !receiver.active && !controller.armed &&
              !controller.captureStarted && !controller.localPlaybackSuppressed && inputs.current == .local)
        end()
        check("revoke_preserves_narrow_grant_and_pair", defaults.data(forKey:oldKey) == oldData &&
              defaults.data(forKey:newKey) == nil && receiver.pairing?.acknowledgement == pair.acknowledgement &&
              !receiver.active && !controller.armed)
        call.shutdown()
        mixed.last = nil
        let result: [String:Any] = [
            "passed":checks.values.allSatisfy { $0 }, "checks":checks, "check_count":checks.count,
            "mac_build":17, "ipad_wire_build":17, "simulated_input_writes":hardware.writes,
            "mix_starts":mixed.starts, "mix_stops":mixed.stops, "simultaneous_readers_max":mixed.maxInUse,
            "synthetic_tone_blocks":["source_A":meter.appA,"source_B":meter.appB,"notification":meter.alert,
                                     "simultaneous":meter.simultaneous,"mic_return":meter.leaked],
            "synthetic_mic_only_on_uplink":sink.meter.uplinkOnly,
            "synthetic_mix_sources":["left-only","right-only","both-channel alert"],
            "uses_production_codec_and_dtls":true, "source_is_synthetic":true,"live_audio":false,
            "hardware_writes":0, "audio_permission_tested":false,"mac_playback_silence_tested":false
        ]
        try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(
            to:URL(fileURLWithPath:"artifacts/system-audio.json"),options:.atomic)
        print("System tests",checks.count,"failed",checks.filter{ !$0.value }.keys.sorted())
        if checks.values.contains(false) { exit(1) }
    }
}
#endif
