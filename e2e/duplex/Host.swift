import Foundation
import Network
import SwiftUI

@main struct FixtureHost {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--terminal") { TerminalFixture.run() }
        let sink = OfflineMicSink()
        let stats = SimCapture.Stats()
        let controller = ReturnController { SimCapture(stats) }
        let receiver = Receiver(pairing: LocalFixture.pair, output: sink, assistant: controller,
                                deviceList: { [OfflineMicSink.device] }, makeListener: LocalFixture.listener,
                                allowPeer: LocalFixture.allow, diagnostics: false)
        let hardware = OfflineInputs()
        let menu = InputSwitch(hardware: hardware, remoteState: receiver.inputState)
        var automation: OneTouch?
        let autoSuite = "fixture-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: autoSuite)!
        var autoPause = false
        var autoRestore = false
        var autoReply = false
        var routeChanged = false
        var routeRestored = false
        var liveOnReconnect = false
        let start = ProcessInfo.processInfo.systemUptime
        var consentTime: Double?
        var secondStart: Double?
        var pausedAtSamples: Int?
        var micDuringPause = false
        var hadConsent = false
        var armedWhileOff = false
        var heardOnHeadset = false
        var resumedHeadset = false
        var speakerReport = false
        var pauseSeen = false
        var lastProbe: UInt32 = 0
        var loopbackRTT: [Int] = []
        var queueMS: [Int] = []
        var phoneStopped = false
        var noAutoStart = false
        var reconnect = false
        var secondSessionNoConsent = false
        var lastState = ""
        var counters = [String: Any]()
        func finish(_ error: String?) -> Never {
            receiver.stop()
            automation?.shutdown()
            prefs.removePersistentDomain(forName: autoSuite)
            let ok = error == nil && sink.meter.uplinkOnly && noAutoStart && phoneStopped && micDuringPause &&
                     reconnect && secondSessionNoConsent && stats.starts >= 3 && stats.stops == stats.starts &&
                     stats.maxInUse == 1 && !sink.active && !controller.armed &&
                     routeChanged && routeRestored && liveOnReconnect && hardware.writes == 6 &&
                     autoPause && autoRestore && autoReply && menu.current == .local &&
                     speakerReport && armedWhileOff && pauseSeen && heardOnHeadset && loopbackRTT.count > 20
            func percentile(_ values: [Int], _ percentage: Double) -> Int {
                guard !values.isEmpty else { return -1 }
                return values.sorted()[Int(Double(values.count - 1) * percentage)]
            }
            counters["remote_pause_visible"] = pauseSeen
            counters["auto_headphone_pause"] = autoPause
            counters["auto_input_restored_during_pause"] = autoRestore
            counters["auto_reacquired_after_pause"] = autoReply
            counters["auto_local_on_stop"] = menu.current == .local
            counters["reports"] = loopbackRTT.count
            counters["loopback_rtt_ms_p50"] = percentile(loopbackRTT, 0.50)
            counters["loopback_rtt_ms_p95"] = percentile(loopbackRTT, 0.95)
            counters["playout_queue_ms_p50"] = percentile(queueMS, 0.50)
            counters["playout_queue_ms_p95"] = percentile(queueMS, 0.95)
            counters["mac_armed_without_capture_while_off"] = armedWhileOff
            counters["speaker_status_on_mac"] = speakerReport
            counters["headset_status_on_mac"] = heardOnHeadset
            counters["menu_saw_uplink_and_switched"] = routeChanged
            counters["menu_reconnected"] = liveOnReconnect
            counters["menu_offered_restore_and_restored"] = routeRestored
            counters["simulated_input_writes"] = hardware.writes
            counters["passed"] = ok
            counters["failure"] = error
            counters["rendered_input"] = sink.meter.values
            counters["no_capture_before_user_start"] = noAutoStart
            counters["mic_continued_while_return_off"] = micDuringPause
            counters["reconnected"] = reconnect
            counters["phone_stop_seen"] = phoneStopped
            counters["new_session_did_not_inherit_consent"] = secondSessionNoConsent
            counters["mic_sessions"] = sink.sessions
            counters["tap_starts"] = stats.starts
            counters["tap_stops"] = stats.stops
            counters["max_live_taps"] = stats.maxInUse
            counters["simulated_tap_buffers"] = stats.blocks
            counters["mic_rendered_samples"] = sink.renderedSamples
            counters["stopped"] = !receiver.active && !sink.active && !controller.armed
            let path = URL(fileURLWithPath: "artifacts/duplex-host.json")
            try? JSONSerialization.data(withJSONObject: counters, options: [.prettyPrinted, .sortedKeys]).write(to: path, options: .atomic)
            print(ok ? "Host PASS" : "Host FAIL")
            exit(ok ? 0 : 1)
        }
        receiver.start()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler {
            menu.tick()
            let now = ProcessInfo.processInfo.systemUptime
            let state = "\(receiver.status) / \(controller.status) / \(sink.sessions) / \(stats.starts) / \(stats.stops)"
            if state != lastState { print(state); fflush(stdout); lastState = state }
            if now - start > 140 || !receiver.active { finish("host timed out or listener failed") }
            if let link = controller.link, link.report.probe != lastProbe {
                lastProbe = link.report.probe
                let report = link.report
                if report.mode == .speaker && report.rendered > 0 && report.audibleRenders > 0 {
                    loopbackRTT.append(link.roundTripMS)
                    queueMS.append(report.queueFrames / 48)
                    speakerReport = report.voiceProcessing && link.description.contains("内置扬声器")
                }
            }
            if receiver.systemPaused && receiver.status == "设备音频暂时被占用" && stats.inUse == 0 {
                pauseSeen = true
            }
            if !hadConsent && receiver.connected && controller.available && controller.link?.report.mode == .speaker {
                if consentTime == nil {
                    consentTime = now
                    controller.choose(.chatGPT)
                }
                if now - (consentTime ?? now) > 0.8 && sink.meter.uplinkOnly {
                    noAutoStart = stats.starts == 0 && controller.frameCount == 0
                    routeChanged = menu.current == .local && menu.toggle() == .confirm &&
                        menu.select(.remote, confirmed: true) == .applied && menu.current == .remote
                    controller.start()
                    hadConsent = true
                }
            }
            if hadConsent && stats.stops == 1 && !controller.available && receiver.connected {
                if !armedWhileOff && controller.link?.report.mode == .off {
                    controller.stop()
                    let clickable = controller.canStart
                    controller.start()
                    armedWhileOff = clickable && controller.waitingForPlayback && stats.inUse == 0 &&
                        controller.status.contains("双向通话")
                }
                if pausedAtSamples == nil { pausedAtSamples = sink.receivedSamples }
                if sink.receivedSamples - (pausedAtSamples ?? 0) > 8000 { micDuringPause = true }
            }
            if hadConsent && sink.sessions >= 2 && stats.starts >= 3 && controller.frameCount >= 8 {
                reconnect = true
                if menu.current == .remote && menu.canSelectRemote { liveOnReconnect = true }
            }
            if hadConsent && reconnect && !receiver.connected && !controller.armed && !phoneStopped {
                phoneStopped = true
                routeRestored = menu.recoveryNeeded && hardware.writes == 1 && menu.toggle() == .applied && menu.current == .local
            }
            if phoneStopped && receiver.connected && sink.sessions >= 3 {
                if secondStart == nil { secondStart = now }
                if !resumedHeadset && now - (secondStart ?? now) > 1.25 && controller.available &&
                    controller.link?.report.mode == .headphones {
                    secondSessionNoConsent = !controller.armed && controller.frameCount == 0 && stats.inUse == 0
                    // Grant once in this temporary preferences domain. The
                    // shipping call coordinator owns all subsequent actions.
                    let auto = OneTouch(receiver: receiver, inputs: menu, hardware: hardware, protector: OfflineGuard(),
                                        defaults: prefs, systemWide: false, inspectInput: { _, _, _ in .remote })
                    automation = auto
                    auto.enable(confirmedOrigin: hardware.local.fingerprint, confirmedApp: .chatGPT,
                                confirmedPair: LocalFixture.pair.acknowledgement)
                    resumedHeadset = true
                }
                if resumedHeadset && receiver.systemPaused && stats.inUse == 0 {
                    autoPause = true
                    if menu.current == .local && hardware.writes == 4 { autoRestore = true }
                }
                if autoRestore && !receiver.systemPaused && menu.current == .remote && stats.inUse == 1 &&
                    hardware.writes == 5 && controller.automatic { autoReply = true }
                if autoReply, let info = controller.link?.report, info.mode == .headphones &&
                    info.output == .hfp && info.gainDB == 6 && info.rendered >= 92000 &&
                    info.audibleRenders > 55 && info.decoded >= 85 && info.residualBlocks == 0 {
                    heardOnHeadset = true
                    finish(nil)
                }
            }
        }
        timer.resume()
        RunLoop.main.run()
    }
}
