#if DUPLEX_TESTS
import AVFoundation
import Network
import CoreAudio

// Execute the shipping Receiver/ReturnController on loopback. Only the HAL
// backend, assistant source, physical sink and child lifetime are simulated.
private final class TestInput: InputHardware {
    let local = InputDevice(id: 601, uid: "BuiltInMicrophoneDevice", name: "internal", role: .local)
    let usb = InputDevice(id: 603, uid: "mock-usb", name: "usb", role: .other, transport: kAudioDeviceTransportTypeUSB)
    let other = InputDevice(id: 608, uid: "unknown-virtual", name: "other", role: .other)
    let remote = InputDevice(id: OfflineMicSink.device.id, uid: "BlackHole2ch_UID", name: "remote", role: .remote)
    var value: InputDevice?
    var pending: InputDevice?
    var delay = false
    var ignore = false
    var unreadable = false
    var unpluggedUSB = false
    var changed: (() -> Void)?
    var writes: [AudioDeviceID] = []
    func read() -> InputSnapshot {
        InputSnapshot(current: unreadable ? 0 : (value ?? local).id,
                      devices: unpluggedUSB ? [local, other, remote] : [local, usb, other, remote])
    }
    func select(_ target: InputDevice) throws {
        writes.append(target.id)
        if ignore { return }
        if delay { pending = target; return }
        manual(target)
    }
    func observe(_ changed: @escaping () -> Void) { self.changed = changed }
    func manual(_ target: InputDevice) { value = target; changed?() }
}

final class Client {
    let session: UUID
    let wire: Wire
    var accepted = false
    var stopped = false
    var busy = false
    var endpoint: TerminalState?
    var failure: TerminalState?
    let speaker = HeadphoneBuffer()
    var decoded: Int { player?.decoded ?? 0 }
    var player: ReturnPlayer?
    let encoder = try! AACEncoder()
    private var offset = 0
    private var next = 0.0
    var volume: Double? = nil
    var sendState = true
    var reportReady = true
    var onRender: (([Float]) -> Void)?
    init(_ pairing: Pairing, session: UUID = UUID(), strict: Bool = false, wantsDuplex: Bool = true) throws {
        self.session = session
        let parameters = try micParameters(pairing)
        parameters.requiredInterfaceType = .loopback
        wire = Wire(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: pairing.port)!, using: parameters))
        let output = speaker
        output.prepareForCall(speaker: false)
        output.setGain(.clear, headphones: true)
        let player = ReturnPlayer(output: output, enabled: wantsDuplex) { [weak wire] kind, bytes in wire?.send(kind, bytes) }
        self.player = player
        wire.onReady = { [weak self] in
            guard let self else { return }
            let hello = Hello(name: "iPad mini · 模拟", duplex: DuplexOffer(session: session, feedbackVersion: 1, stateVersion: 1,
                terminalVersion: strict ? 1 : nil, wantsDuplex: strict ? wantsDuplex : nil))
            self.wire.send(1, try! JSONEncoder().encode(hello))
        }
        wire.onHeartbeat = { [weak self] in self?.player?.heartbeat() }
        wire.onFrame = { [weak self] kind, data in
            guard let self else { return }
            switch kind {
            case 3:
                self.failure = TerminalState(stopPacket: data)
                self.busy = data == Data([1])
                self.stopped = true
                self.wire.remoteEnded("test")
            case AudioKind.terminal: self.endpoint = TerminalState(packet: data)
            case 6: self.accepted = true
            case AudioKind.status: self.player?.receiveStatus(data)
            case AudioKind.downlink: self.player?.receiveAudio(data)
            case AudioKind.playbackReport:
                guard self.reportReady else { return }
                self.player?.respond(to: data, mode: .headphones, voiceProcessing: true,
                                     readiness: .ready, repairs: 0, outputKind: .hfp, gainDB: output.gain.rawValue)
            case AudioKind.callState:
                if self.sendState { self.wire.send(AudioKind.callState, Data([1, 2])) }
            default: break
            }
        }
        wire.start()
    }

    func pump() {
        let stamp = ProcessInfo.processInfo.systemUptime
        guard !stopped, accepted, let volume, stamp >= next else { return }
        next = stamp + 0.018
        var target = [Float](repeating: 0, count: 1024)
        _ = speaker.render(&target, frames: target.count, now: stamp)
        onRender?(target)
        let block = TestSignal.block(volume, offset: offset, frames: 1024)
        offset += 1024
        for frame in (try? encoder.encode(block))?.packets ?? [] {
            wire.send(AudioKind.uplink, audioEnvelope(frame, uptime: stamp))
        }
    }

    func end() { stopped = true; wire.finish(); player?.close() }
}

#if !PAIRING_CHECK
@main enum OneTouchCheck {
    @MainActor static func main() throws {
        var pair = LocalFixture.pair
        pair.port = 55426
        var second = try Pairing.fresh(host: "127.0.0.1", name: "different")
        second.port = pair.port
        let suite = "offline-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var checks = [String: Bool]()
        var handshakeResults = [Bool]()
        var pending = [Int]()
        func check(_ name: String, _ value: Bool) {
            checks[name] = value
            print(value ? "PASS" : "FAIL", name)
            fflush(stdout)
        }
        let audio = OfflineMicSink()
        let stats = SimCapture.Stats()
        let assistant = ReturnController { SimCapture(stats) }
        let receiver = Receiver(pairing: pair, output: audio, assistant: assistant, deviceList: { [OfflineMicSink.device] },
                                makeListener: LocalFixture.listener, allowPeer: LocalFixture.allow, diagnostics: false)
        let hardware = TestInput()
        let inputs = InputSwitch(hardware: hardware, remoteState: receiver.inputState)
        let watcher = OfflineGuard()
        var time = 100.0
        var route: AssistantInputRoute?
        let inspect: (AssistantApp, AudioDeviceID, AudioDeviceID?) -> AssistantInputRoute = { _, id, original in
            if let route { return route }
            let current = hardware.read().current
            return current == id ? .remote : (current == original ? .original : .other)
        }
        var auto = OneTouch(receiver: receiver, inputs: inputs, hardware: hardware, protector: watcher,
                            defaults: prefs, systemWide: false, automatic: false, inspectInput: inspect, now: { time })
        var phone: Client?
        func exercise(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                let previous = Date()
                phone?.pump()
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.006))
                time += Date().timeIntervalSince(previous)
                auto.tick()
            }
        }
        func start(_ id: UUID = UUID(), sound: Double? = TestSignal.microphone,
                   strict: Bool = false, wantsDuplex: Bool = true) throws {
            phone = try Client(pair, session: id, strict: strict, wantsDuplex: wantsDuplex)
            phone?.volume = sound
            exercise(0.72)
            handshakeResults.append(phone?.accepted == true && receiver.connected && receiver.callID == id)
        }
        func stop() {
            phone?.end()
            exercise(0.28)
            pending.append(receiver.pendingHandshakeCount)
            phone = nil
        }
        func enable(_ device: InputDevice) {
            auto.enable(confirmedOrigin: device.fingerprint, confirmedApp: assistant.selected,
                        confirmedPair: pair.acknowledgement)
        }

        check("idle_requires_grant", !auto.enabled && !receiver.active && hardware.writes.isEmpty && assistant.selected == .chatGPT)
        enable(hardware.usb)
        check("stale_confirmation_cannot_switch", !auto.enabled && hardware.writes.isEmpty)
        enable(hardware.local)
        exercise(0.25)
        check("standby_does_not_capture", auto.enabled && receiver.active && !receiver.connected &&
              hardware.writes.isEmpty && stats.starts == 0)
        check("standby_no_manual_instruction", auto.replyText.contains("自动回传") && !auto.replyText.contains("点"))
        try PreviewRenderer.render("standby", receiver: receiver, menu: inputs, auto: auto)
        try start(sound: nil)
        check("hello_alone_is_not_audio", phone?.accepted == true && receiver.connected && hardware.writes.isEmpty && stats.starts == 0)
        check("waiting_for_signal_clear", auto.replyText == "收到麦克风声音后自动回传")
        phone?.volume = 0
        exercise(0.35)
        check("silent_packets_no_auto_switch", audio.renderedSamples > 0 && hardware.writes.isEmpty && stats.starts == 0)
        phone?.volume = TestSignal.microphone
        exercise(0.7)
        check("one_action_starts_both", inputs.current == .remote && auto.ownsInput && watcher.alive &&
              stats.inUse == 1 && (phone?.decoded ?? 0) > 1 && audio.meter.uplinkOnly)
        check("headphone_metadata_on_mac", assistant.link?.report.output == .hfp &&
              assistant.link?.report.gainDB == 6 && assistant.link?.description.contains("HFP") == true)
        try PreviewRenderer.render("automatic", receiver: receiver, menu: inputs, auto: auto)
        let rival = try Client(pair)
        exercise(0.35)
        check("second_device_busy", rival.busy && receiver.callID == phone?.session && stats.inUse == 1 && audio.sessions == 1)
        rival.end()
        exercise(0.95)
        check("rejected_device_does_not_leak_handshakes", receiver.pendingHandshakeCount == 0)
        receiver.selectSlot(.phone, load: { _ in second })
        check("slot_locked_during_call", receiver.slot == .tablet && receiver.pairing?.acknowledgement == pair.acknowledgement)
        phone?.sendState = false
        phone?.player?.setEnabled(false)
        phone?.volume = nil
        phone?.wire.send(AudioKind.callState, Data([1, 1]))
        exercise(0.3)
        check("pause_immediately_releases_capture", stats.inUse == 0 && receiver.systemPaused && !receiver.hasLiveAudio)
        check("interrupted_ui_matches_capture", auto.replyText.contains("已暂停回传"))
        time += 2.25
        exercise(0.10)
        check("long_pause_returns_home", inputs.current == .local && !watcher.alive)
        phone?.sendState = true
        phone?.wire.send(AudioKind.callState, Data([1, 2]))
        phone?.player?.setEnabled(true)
        exercise(0.2)
        check("resume_requires_new_audio", stats.inUse == 0 && inputs.current == .local)
        phone?.volume = TestSignal.microphone
        exercise(0.5)
        check("original_device_resumed", stats.inUse == 1 && inputs.current == .remote && hardware.writes.count == 3)
        phone?.player?.setEnabled(false)
        exercise(0.2)
        check("user_disables_reply_uplink_stays", stats.inUse == 0 && receiver.hasLiveAudio && inputs.current == .remote)
        phone?.player?.setEnabled(true)
        exercise(0.3)
        check("user_reenables_reply", stats.inUse == 1)
        assistant.manualStop()
        exercise(0.4)
        check("manual_return_stop_sticks", stats.inUse == 0 && !assistant.armed)
        check("manual_stop_no_false_prompt", auto.replyText == "回传已关闭")
        stop()
        check("stop_restores_and_stays_listening", inputs.current == .local && !auto.ownsInput &&
              !receiver.connected && receiver.active && stats.inUse == 0)
        // Current negotiated mode. Drive the product button path against a
        // real loopback wire. Only the selected process IO properties and
        // the physical devices are supplied by the fixture.
        let baseStarts = stats.exclusiveStarts
        let firstWrites = hardware.writes.count
        try start(sound: nil, strict: true)
        check("terminal_hello_does_not_take_input", auto.managesTerminal && !auto.terminal.ready &&
              !assistant.armed && hardware.writes.count == firstWrites && phone?.endpoint == .waiting)
        phone?.volume = 0
        exercise(0.2)
        check("terminal_silent_packets_not_a_call", !auto.ownsInput && !auto.terminal.ready && stats.inUse == 0)
        phone?.volume = TestSignal.microphone
        exercise(1.6)
        check("terminal_both_paths_proven", auto.ownsInput && stats.exclusiveStarts == baseStarts + 1 &&
              assistant.localPlaybackSuppressed && auto.observedInput == .remote &&
              auto.terminal == .played && phone?.endpoint == .played &&
              (phone?.speaker.snapshot.audibleRenders ?? 0) > 0 && audio.meter.uplinkOnly)
        stop()
        check("terminal_stop_releases_both", inputs.current == .local && !assistant.localPlaybackSuppressed &&
              assistant.playbackReleased == true &&
              receiver.active && !receiver.connected && stats.inUse == 0 && !watcher.alive && !auto.ownsInput)
        exercise(0.5)
        check("terminal_stop_verifies_active_original", auto.observedInput == .original)
        route = .idle
        try start(strict: true)
        check("idle_client_never_claims_active_input", inputs.current == .remote &&
              auto.terminal == .awaitingAssistant && !auto.terminal.ready)
        route = .remote
        exercise(0.8)
        check("opening_assistant_later_requires_no_click", auto.terminal.ready && assistant.localPlaybackSuppressed)
        phone?.sendState = false
        phone?.volume = nil
        phone?.player?.setEnabled(false)
        phone?.wire.send(AudioKind.callState, Data([1, 1]))
        exercise(0.2)
        check("terminal_pause_closes_player", auto.terminal == .paused && stats.inUse == 0 && !auto.terminal.ready)
        time += 2.5
        exercise(0.1)
        check("terminal_pause_returns_original", inputs.current == .local && !watcher.alive)
        phone?.wire.send(AudioKind.callState, Data([1, 2]))
        phone?.sendState = true
        phone?.player?.setEnabled(true)
        phone?.volume = TestSignal.microphone
        exercise(0.85)
        check("terminal_resume_needs_fresh_media", auto.terminal.ready && inputs.current == .remote &&
              stats.inUse == 1 && assistant.localPlaybackSuppressed)
        stop()
        route = .original
        try start(strict: true)
        check("pinned_client_not_reported_as_remote", inputs.current == .remote && !auto.terminal.ready &&
              auto.observedInput == .original && phone?.endpoint == .checkingInput)
        time += 3.1
        exercise(0.35)
        check("pinned_client_unwinds_both", phone?.failure == .inputConflict && inputs.current == .local &&
              stats.inUse == 0 && !receiver.connected && receiver.active && !watcher.alive)
        stop()
        route = .unknown
        try start(strict: true)
        time += 3.1
        exercise(0.35)
        check("unknown_client_unwinds_both", phone?.failure == .inputFailure && inputs.current == .local &&
              stats.inUse == 0 && !receiver.connected && !watcher.alive)
        stop()
        route = nil
        stats.reject = true
        let beforeDenied = hardware.writes.count
        phone = try Client(pair, strict: true)
        phone?.volume = TestSignal.microphone
        exercise(0.75)
        check("denied_tap_never_acquires_input", phone?.failure == .outputFailure &&
              hardware.writes.count == beforeDenied && inputs.current == .local && !watcher.alive)
        stop()
        stats.reject = false
        try start(strict: true)
        hardware.manual(hardware.usb)
        exercise(0.35)
        check("terminal_external_override_not_overwritten", inputs.inputs.selected == hardware.usb &&
              phone?.failure == .manualChange && stats.inUse == 0 && !auto.ownsInput)
        stop()
        hardware.unpluggedUSB = true
        hardware.manual(hardware.remote)
        exercise(0.2)
        check("vanished_intermediate_cannot_strand_virtual_input", inputs.current == .local && !auto.ownsInput)
        hardware.unpluggedUSB = false
        try start(strict: true)
        hardware.manual(hardware.usb)
        exercise(0.35)
        stop()
        time += 4
        hardware.unpluggedUSB = true
        let beforeLateChange = hardware.writes.count
        hardware.manual(hardware.remote)
        exercise(0.2)
        check("no_stale_handoff_write", hardware.writes.count == beforeLateChange && inputs.current == .remote)
        hardware.unpluggedUSB = false
        hardware.manual(hardware.local)
        try start(strict: true)
        let keepID = phone!.session
        phone?.wire.close("no path")
        phone = nil
        exercise(1.7)
        time += 2.5
        exercise(0.2)
        check("terminal_lost_packets_restore_and_release", inputs.current == .local && !watcher.alive &&
              !assistant.localPlaybackSuppressed && stats.inUse == 0)
        try start(keepID, strict: true)
        check("terminal_reconnect_proves_new_media", auto.terminal.ready && inputs.current == .remote &&
              stats.inUse == 1 && stats.maxInUse == 1)
        stop()
        check("terminal_repeated_stop_restores_both", inputs.current == .local && stats.inUse == 0 &&
              stats.starts == stats.stops && !auto.ownsInput && !watcher.alive)
        try start(strict: true, wantsDuplex: false)
        check("explicit_mic_only_remains_opt_in", !auto.managesTerminal && inputs.current == .remote &&
              !assistant.armed && !assistant.localPlaybackSuppressed)
        stop()
        try start()
        check("second_call_no_mac_click", stats.inUse == 1 && inputs.current == .remote)
        hardware.manual(hardware.usb)
        exercise(0.20)
        stop()
        check("never_override_manual_external", inputs.inputs.selected == hardware.usb && !watcher.alive && stats.inUse == 0)
        let savedWrites = hardware.writes.count
        try start()
        check("authorization_not_portable_to_usb", hardware.writes.count == savedWrites && stats.inUse == 0)
        stop()
        auto.disable()
        enable(hardware.usb)
        try start()
        let usbStarted = inputs.current == .remote && assistant.armed
        stop()
        check("explicit_usb_restores_exact_origin", usbStarted && inputs.inputs.selected == hardware.usb)
        watcher.shouldSucceed = false
        try start()
        check("no_guard_no_switch", !watcher.alive && inputs.inputs.selected == hardware.usb && !assistant.armed)
        stop()
        watcher.shouldSucceed = true
        watcher.delay = true
        try start()
        let cancelled = watcher.callback
        stop()
        cancelled?(true)
        check("late_arm_ack_ignored", !watcher.alive && inputs.inputs.selected == hardware.usb && !assistant.armed)
        watcher.delay = false
        hardware.delay = true
        try start()
        stop()
        hardware.delay = false
        if let late = hardware.pending { hardware.manual(late) }
        exercise(0.15)
        check("late_hal_publication_still_restored", inputs.inputs.selected == hardware.usb && !watcher.alive)
        try start()
        receiver.muted = true
        phone?.volume = nil
        time += 10
        exercise(0.15)
        check("mute_cannot_enable_local_mic", inputs.current == .remote && watcher.alive)
        receiver.muted = false
        phone?.volume = TestSignal.microphone
        exercise(0.35)
        let original = phone?.session ?? UUID()
        phone?.wire.close("fixture link failure")
        phone = nil
        exercise(0.95)
        try start(original)
        check("resume_no_stale_pause_text", !auto.message.contains("暂停"))
        check("short_reconnect_single_capture", receiver.hasLiveAudio && receiver.callID == original &&
              stats.inUse == 1 && stats.maxInUse == 1 && inputs.current == .remote)
        phone?.wire.close("fixture offline")
        phone = nil
        exercise(1.7)
        time += 3
        exercise(0.15)
        check("unannounced_loss_restores", inputs.inputs.selected == hardware.usb && stats.inUse == 0 && !watcher.alive)
        time += 46
        try start(original)
        check("expired_session_not_rearmed", inputs.inputs.selected == hardware.usb && stats.inUse == 0)
        stop()
        try start()
        watcher.disarm()
        exercise(0.25)
        check("watcher_loss_restores_safely", !auto.ownsInput && inputs.inputs.selected == hardware.usb && !assistant.armed)
        stop()
        try start()
        hardware.unreadable = true
        let writesBeforePause = hardware.writes.count
        stop()
        check("unreadable_input_no_blind_write", watcher.alive && auto.ownsInput && stats.inUse == 0 &&
              hardware.writes.count == writesBeforePause)
        hardware.unreadable = false
        exercise(0.2)
        check("short_hal_gap_restores_original", inputs.inputs.selected == hardware.usb && !watcher.alive)
        try start()
        hardware.unreadable = true
        let writesBeforeTimeout = hardware.writes.count
        stop()
        time += 3
        hardware.unreadable = false
        exercise(0.18)
        check("stale_hal_cannot_change_later", !watcher.alive && !auto.ownsInput &&
              hardware.writes.count == writesBeforeTimeout && auto.message.contains("检查输入"))
        hardware.manual(hardware.usb)
        try start()
        hardware.unpluggedUSB = true
        let beforeUnplug = hardware.writes.count
        stop()
        check("unavailable_origin_never_substitutes_mic", hardware.writes.count == beforeUnplug &&
              !watcher.alive && auto.message.contains("原麦克风不可用"))
        hardware.unpluggedUSB = false
        hardware.manual(hardware.usb)
        try start()
        auto.sleep()
        exercise(0.2)
        check("sleep_revokes_capture", !receiver.active && stats.inUse == 0 && !watcher.alive && inputs.inputs.selected == hardware.usb)
        phone = nil
        auto.wake()
        time += 2
        exercise(0.2)
        check("wake_only_listens", receiver.active && !receiver.connected && stats.inUse == 0)
        auto.listen(false)
        time += 30
        exercise(0.2)
        check("manual_listener_stop_sticks", !receiver.active && !auto.listening)
        receiver.selectSlot(.phone, load: { account in account == "phone-v1" ? second : nil })
        check("new_slot_separate_pairing_and_consent", receiver.slot == .phone && !auto.enabled &&
              receiver.pairing?.acknowledgement == second.acknowledgement && !receiver.active)
        receiver.selectSlot(.tablet, load: { account in account == "primary" ? pair : nil })
        check("primary_slot_restored", receiver.slot == .tablet && auto.enabled && !auto.listening &&
              receiver.pairing?.acknowledgement == pair.acknowledgement)
        auto.listen(true)
        exercise(0.2)
        auto.shutdown()
        auto = OneTouch(receiver: receiver, inputs: inputs, hardware: hardware, protector: OfflineGuard(),
                        defaults: prefs, systemWide: false, automatic: false, inspectInput: inspect, now: { time })
        exercise(0.3)
        check("relaunch_standby_uses_existing_consent", auto.enabled && receiver.active && stats.inUse == 0 &&
              receiver.assistant.selected == .chatGPT)
        try start()
        check("relaunch_auto_call", auto.ownsInput && stats.inUse == 1)
        assistant.choose(.classic)
        exercise(0.25)
        check("changing_assistant_revokes_authority", !auto.enabled && stats.inUse == 0 &&
              inputs.inputs.selected == hardware.usb)
        stop()
        assistant.choose(nil)
        enable(hardware.usb)
        try start()
        check("mic_only_grant_never_opens_a_tap", inputs.current == .remote && !assistant.armed &&
              stats.inUse == 0 && auto.advice == 4)
        auto.listen(false)
        exercise(0.20)
        check("mac_user_stop_restores", !receiver.active && inputs.inputs.selected == hardware.usb && !auto.ownsInput)
        auto.shutdown()
        check("all_expected_handshakes_confirmed", handshakeResults.count >= 11 && handshakeResults.allSatisfy { $0 })
        check("no_phantom_handshake_after_repeated_stops", pending.count >= 8 && pending.allSatisfy { $0 == 0 })
        let success = checks.values.allSatisfy { $0 } && stats.starts == stats.stops
        let report: [String: Any] = ["passed": success, "checks": checks, "max_captures": stats.maxInUse,
            "starts": stats.starts, "stops": stats.stops, "hardware_write": false, "real_5g": false, "handshakes": handshakeResults.count,
            "pending_after_stops": pending,
            "method": "authenticated loopback, production receiver, synthetic audio and simulated HAL inputs"]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/duplex-onetouch.json"), options: .atomic)
        if !success { exit(1) }
    }
}
#endif
#endif
