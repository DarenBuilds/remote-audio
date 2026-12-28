import Foundation
import SwiftUI

// Only this fixture uses a synthetic speaker and Core Audio inputs. It
// enters via the production buttons with no Mac controls between calls.
#if os(iOS) && targetEnvironment(simulator) && DUPLEX_SCENARIO
@MainActor
extension PadScenario {
    func terminalRun() async {
        let target = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("terminal-button.json")
        var checks = [String: Bool]()
        func wait(_ timeout: TimeInterval, _ predicate: () -> Bool) async -> Bool {
            let start = ProcessInfo.processInfo.systemUptime
            while !predicate() && ProcessInfo.processInfo.systemUptime - start < timeout {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return predicate()
        }
        checks["idle_before_button"] = !mic.active && !source.running && mic.wantsPlayback
        for index in 1...2 {
            let start = source.meter.detected
            mic.mainButton()
            let opened = await wait(11) {
                self.mic.terminal == .played && self.mic.sending && self.mic.receiving &&
                self.source.meter.detected - start >= 18
            }
            checks["call_\(index)_remote_receipt"] = opened && source.meter.replyOnly &&
                mic.displayStatus == "通话中" && mic.playback.snapshot.audibleRenders > 0
            if !opened { break }
            if index == 1 {
                let rendered = source.meter.detected
                mic.simulateNetworkLoss()
                checks["loss_closes_media"] = !mic.sending && !mic.receiving &&
                    mic.playback.snapshot.queued == 0 && mic.terminal == nil
                let resumed = await wait(11) {
                    self.mic.terminal == .played && self.mic.sending && self.mic.receiving &&
                    self.source.meter.detected > rendered + 20
                }
                checks["automatic_reconnect"] = resumed && source.meter.replyOnly
                if !resumed { break }
            }
            mic.mainButton()
            let final = source.meter.detected
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            checks["call_\(index)_stays_stopped"] = !mic.active && !mic.receiving && !mic.sending &&
                mic.terminal == nil && !source.running && mic.playback.snapshot.queued == 0 &&
                source.meter.detected == final
        }
        let passed = checks.count == 7 && checks.values.allSatisfy { $0 }
        let evidence: [String: Any] = ["passed": passed, "checks": checks, "physical_audio": false,
                                        "synthetic_reply": source.meter.values, "graph_starts": source.starts]
        if mic.active { mic.stop() }
        try? JSONSerialization.data(withJSONObject: evidence, options: .sortedKeys).write(to: target, options: .atomic)
    }
}
#elseif os(macOS) && DUPLEX_TESTS
@MainActor
enum TerminalFixture {
    static func run() -> Never {
        let name = "terminal-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: name)!
        let stats = SimCapture.Stats()
        stats.systemOnly = true
        let output = OfflineMicSink()
        let assistant = ReturnController { SimCapture(stats) }
        let receiver = Receiver(pairing: LocalFixture.pair, output: output, assistant: assistant,
            deviceList: { [OfflineMicSink.device] }, makeListener: LocalFixture.listener,
            allowPeer: LocalFixture.allow, diagnostics: false)
        let hardware = OfflineInputs()
        let guardProcess = OfflineGuard()
        let menu = InputSwitch(hardware: hardware, remoteState: receiver.inputState)
        let auto = OneTouch(receiver: receiver, inputs: menu, hardware: hardware,
            protector: guardProcess, defaults: preferences, inspectInput: { _, id, previous in
                let current = hardware.read().current
                return current == id ? .remote : (current == previous ? .original : .other)
            })
        guard let consent = auto.prepareSystemConsent() else { fatalError("Missing system consent") }
        auto.confirmSystem(consent)
        let ui = CommandLine.arguments.contains("--ui")
        let end = Date().addingTimeInterval(ui ? 180 : 53)
        var observedSessions = Set<Int>()
        // A DTLS close can reach the server before reconnect, or the new
        // transport can displace the stale one during the same run-loop turn.
        // Check teardown synchronously for each authenticated transport. Never
        // count a moment of disconnection as one of the two user stops.
        var bindings: [Int: UUID] = [:]
        var detached: [Int] = []
        output.didEnd = { [weak auto, weak assistant] index in
            if auto?.ownsInput == false && !guardProcess.alive && menu.current == .local &&
               assistant?.armed == false && assistant?.playbackReleased == true && stats.inUse == 0 {
                detached.append(index)
            }
        }
        var userStops = Set<Int>()
        var gapBeforeReconnect = false
        var sinceEnd: Date?
        var refusedManual = true
        while Date() < end {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            if receiver.connected && auto.terminal == .played && auto.ownsInput &&
               auto.observedInput == .remote && menu.current == .remote && guardProcess.alive &&
               assistant.localPlaybackSuppressed && stats.inUse == 1 && receiver.hasLiveAudio {
                if let call = receiver.callID { bindings[output.sessions] = call }
                if observedSessions.insert(output.sessions).inserted {
                    try? PreviewRenderer.render(ui ? "ui-active" : "terminal", receiver: receiver, menu: menu, auto: auto)
                }
            }
            if assistant.armed && !assistant.automatic { refusedManual = false }
            if !receiver.connected && receiver.active && !output.active && !assistant.armed && assistant.playbackReleased == true &&
               !auto.ownsInput && !guardProcess.alive && menu.current == .local && stats.inUse == 0 &&
               auto.observedInput == .original && observedSessions.contains(output.sessions) {
                if output.sessions == 1 { gapBeforeReconnect = true }
                if receiver.status == receiver.slot.label + " 已停止" && userStops.insert(output.sessions).inserted &&
                   userStops == (ui ? Set([1]) : Set([2, 3])) {
                    sinceEnd = Date()
                }
            }
            if let sinceEnd, Date().timeIntervalSince(sinceEnd) > 0.95 { break }
        }
        if ui {
            let checks = [
                "real_button_triggered_simulated_system_capture": stats.systemStarts == 1 && stats.starts == 1,
                "remote_microphone_and_output_acknowledged": observedSessions == [1] && bindings[1] != nil,
                "stopped_from_tablet": userStops == [1],
                "local_recovery": detached == [1] && menu.current == .local && stats.stops == 1 && guardProcess.alive == false,
                "idle_and_armed": receiver.active && !receiver.connected && !assistant.armed && !auto.ownsInput
            ]
            let passed = checks.values.allSatisfy { $0 }
            let report: [String: Any] = ["checks": checks, "passed": passed, "physical_audio": false]
            try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
                .write(to: URL(fileURLWithPath: "artifacts/ui-tablet-host.json"), options: .atomic)
            auto.shutdown()
            preferences.removePersistentDomain(forName: name)
            exit(passed ? 0 : 1)
        }
        let checks = ["system_granted_before_listener": auto.systemWide && stats.systemStarts >= 3 && stats.systemStarts == stats.starts,
                      "both_calls_and_reconnect": observedSessions == Set([1, 2, 3]),
                      "reconnect_same_call_second_start_distinct": bindings.count == 3 &&
                            bindings[1] == bindings[2] && bindings[2] != bindings[3],
                      "both_stops_and_original_client": userStops == Set([2, 3]) && auto.observedInput == .original,
                      "both_paths_released_at_every_detach": detached == [1, 2, 3] && hardware.writes == 6,
                      "manual_return_never_needed": refusedManual && stats.exclusiveStarts == stats.starts,
                      "only_user_signal_on_mac_input": output.meter.uplinkOnly,
                      "no_overlapping_return": stats.starts >= 3 && stats.maxInUse == 1 && stats.starts == stats.stops,
                      "listener_stays_idle": receiver.active && !receiver.connected && !guardProcess.alive &&
                           menu.current == .local && receiver.pendingHandshakeCount == 0 && !assistant.armed]
        let ok = checks.values.allSatisfy { $0 }
        let result: [String: Any] = ["passed": ok, "checks": checks, "mock_input_changes": hardware.writes,
            "restorations": userStops.count, "stopped_sessions": userStops.sorted(),
            "restored_at_disconnect": detached, "observed_idle_before_reconnect": gapBeforeReconnect,
            "physical_audio": false, "mock_assistant_input": true,
            "sessions": observedSessions.sorted(), "synthetic_uplink": output.meter.values]
        try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
            .write(to: URL(fileURLWithPath: "artifacts/duplex-terminal-mac.json"), options: .atomic)
        auto.shutdown()
        preferences.removePersistentDomain(forName: name)
        exit(ok ? 0 : 1)
    }
}
#endif
