#if DUPLEX_SCENARIO && PAIRING_SIMULATOR && targetEnvironment(simulator)
import Foundation
import Security

// This task runs only inside a fresh simulator UUID. The shipping selector
// is deliberately unavailable to the fixture, even on that simulator.
@MainActor enum PairingPadCheck {
    static func run() async {
        let prefs = UserDefaults.standard
        let suite = Bundle.main.bundleIdentifier!
        var checks = [String: Bool]()
        var statuses = [String: OSStatus]()
        let service = PairStore.namespace + ".isolated.simulator.pairing"
        let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pairing-check.json")
        let old = Pairing(host: "100.64.0.2", port: 48140, key: LocalFixture.pair.key, name: "Offline Mac")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let value = try! encoder.encode(old)
        var query: PairKeychain.Query = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "primary"
        ]
        let system = PairKeychain.system
        let existing = output.deletingLastPathComponent().appendingPathComponent("simulator-seed.json")
        checks["legacy_document_retained"] = FileManager.default.fileExists(atPath: existing.path)
        let ackKey = PhonePairingPresentation.ackDefaultsKey
        checks["legacy_ack_ready_before_write"] = prefs.string(forKey: ackKey) == old.acknowledgement
        checks["legacy_container_retained"] = prefs.persistentDomain(forName: suite)?[ackKey] as? String == old.acknowledgement
        var readCount = 0
        var adds = 0
        var isolated = true
        var denied = false
        var protected = true
        var corrupt = false
        var injectDuplicate = false
        var lastAccess = ""
        let scoped = PairKeychain(read: { attributes in
            let item = attributes[kSecAttrAccount as String] as? String ?? ""
            guard let target = attributes[kSecAttrService as String] as? String,
                  (target == service && item == "primary") ||
                    (target == service + ".independent.v1" && item.hasPrefix("primary.")) else {
                isolated = false
                return (errSecParam, nil)
            }
            readCount += 1
            lastAccess = item
            if denied { return (errSecAuthFailed, nil) }
            if corrupt { return (errSecSuccess, Data([0xff])) }
            return system.read(attributes)
        }, add: { attributes in
            guard attributes[kSecAttrService as String] as? String == service + ".independent.v1",
                  let item = attributes[kSecAttrAccount as String] as? String, item.hasPrefix("primary.") else {
                isolated = false
                return errSecParam
            }
            protected = protected && attributes[kSecAttrAccessible as String] as? String ==
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
            adds += 1
            if injectDuplicate { return errSecDuplicateItem }
            return system.add(attributes)
        })
        // Store calls are serial and every observation follows the worker's
        // main-thread completion. No microphone is requested or started.
        let audio = OfflinePadAudio()
        func makePhone() -> PhoneMic {
            PhoneMic(audio: audio, diagnosticsEnabled: false, preferences: prefs,
                     vault: PairingVault(keychain: scoped))
        }
        func settle(_ phone: PhoneMic) async {
            for _ in 0..<500 {
                if !phone.pairingBusy { return }
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
            checks["no_hung_request"] = false
        }
        let key = PhonePairingPresentation.ackDefaultsKey
        let mic = makePhone()
        checks["no_read_at_install"] = readCount == 0 && mic.pairing == nil && !mic.canStart && !mic.active
        denied = true
        mic.mainButton()
        mic.mainButton()
        mic.start()
        await settle(mic)
        checks["denied_single_read_no_auto_pair"] = mic.pairingFailure == PairingFailure(.read, errSecAuthFailed) &&
            mic.pairing == nil && !mic.canStart && !mic.active && adds == 0 && readCount == 1
        denied = false
        corrupt = true
        mic.mainButton()
        await settle(mic)
        checks["invalid_payload_stays_unpaired"] = mic.pairingFailure?.stage == .decode && !mic.canStart && adds == 0
        corrupt = false
        mic.mainButton()
        await settle(mic)
        statuses["recover"] = mic.pairingFailure?.code ?? errSecSuccess
        checks["recover_from_main_action"] = mic.pairing?.acknowledgement == old.acknowledgement &&
            mic.canStart && !mic.active && adds == 0 && lastAccess == "primary"
        checks["ack_preserved"] = prefs.string(forKey: key) == old.acknowledgement
        if case .paired = mic.pairingKind { checks["existing_ack_visible"] = true }
        else { checks["existing_ack_visible"] = false }
        mic.pair(old.duplexURL!.absoluteString)
        await settle(mic)
        checks["legacy_rescan_no_duplicate"] = adds == 0 && !mic.independent
        var wrong = old
        wrong.port = 48139
        var publicRoute = old
        publicRoute.host = "203.0.113.4"
        let inputs = ["100.64.0.2", old.url!.absoluteString, wrong.duplexURL!.absoluteString,
                      publicRoute.independentURL!.absoluteString, "remotemicduplex://pair-v2?p=not-valid"]
        for (index, link) in inputs.enumerated() {
            var accepted: Bool?
            mic.pair(link) { accepted = $0 }
            await settle(mic)
            checks["reject_invalid_\(index)"] = accepted == false && adds == 0 &&
                mic.pairing?.acknowledgement == old.acknowledgement
        }
        let candidate = Pairing(host: old.host, port: old.port, key: String(repeating: "34", count: 32), name: "New")
        let link = candidate.independentURL!.absoluteString
        injectDuplicate = true
        mic.pair(link)
        await settle(mic)
        checks["duplicate_add_does_not_update"] = mic.pairingFailure == PairingFailure(.add, errSecDuplicateItem) &&
            mic.pairing?.acknowledgement == old.acknowledgement && !mic.independent && !mic.hasPendingPair
        injectDuplicate = false
        denied = true
        var accepted: Bool?
        mic.pair(link) { accepted = $0 }
        mic.start()
        await settle(mic)
        statuses["independent_readback_injected_denial"] = mic.pairingFailure?.code ?? errSecSuccess
        checks["readback_failure_keeps_old"] = accepted == false && mic.hasPendingPair && !mic.independent &&
            mic.pairing?.acknowledgement == old.acknowledgement && !mic.active && adds == 2
        let pending = lastAccess
        mic.pair(link)
        await settle(mic)
        checks["new_scan_while_pending_cannot_duplicate"] = adds == 2 && mic.pairingFailure?.stage == .pending
        denied = false
        mic.verifyNewPairing()
        await settle(mic)
        statuses["verified"] = mic.pairingFailure?.code ?? errSecSuccess
        checks["retry_same_locator_switches"] = mic.independent && !mic.hasPendingPair && !mic.active &&
            mic.pairing?.acknowledgement == candidate.acknowledgement && mic.canStart &&
            lastAccess == pending && pending != "primary" && adds == 2
        checks["accessibility_device_only"] = protected && isolated
        checks["old_ack_not_overwritten"] = prefs.string(forKey: key) == old.acknowledgement
        let again = makePhone()
        await settle(again)
        checks["confirmed_relaunch_without_recording"] = again.independent && again.canStart && !again.active &&
            again.pairing?.acknowledgement == candidate.acknowledgement && lastAccess == pending
        again.disablePairing()
        let before = readCount
        let disabled = makePhone()
        await settle(disabled)
        checks["user_disable_stays_disabled"] = !disabled.canStart && disabled.pairing == nil &&
            readCount == before && !disabled.active
        disabled.mainButton()
        await settle(disabled)
        checks["manual_enable_after_disable"] = disabled.canStart && disabled.independent && !disabled.active
        denied = true
        disabled.recoverPairing(original: true)
        await settle(disabled)
        checks["failed_switch_retains_independent"] = disabled.independent &&
            disabled.pairing?.acknowledgement == candidate.acknowledgement && lastAccess == "primary"
        denied = false
        disabled.recoverPairing(original: true)
        await settle(disabled)
        checks["switch_back_no_rewrite"] = !disabled.independent &&
            disabled.pairing?.acknowledgement == old.acknowledgement && adds == 2
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = system.read(query)
        checks["original_byte_identical"] = status == errSecSuccess && data == value
        let preferences = try! PropertyListSerialization.data(fromPropertyList: prefs.persistentDomain(forName: suite) ?? [:],
                                                               format: .binary, options: 0)
        checks["no_secret_in_preferences"] = [candidate.key, old.key, link, "remotemicduplex://"].allSatisfy {
            preferences.range(of: Data($0.utf8)) == nil
        }
        checks["pairing_never_starts_audio"] = audio.starts == 0 && !disabled.active && !disabled.sending
        checks["only_test_namespace"] = isolated && service != PairStore.service
        checks["sim_prefs_ready_for_immediate_termination"] = prefs.synchronize()
        let index = PairingVault.directoryURL.appendingPathComponent("primary.json")
        let metadata = try? Data(contentsOf: index)
        checks["selected_written_v12"] = metadata != nil
        checks["index_nonsecret"] = [old.key, candidate.key, "remotemicduplex://"].allSatisfy {
            metadata?.range(of: Data($0.utf8)) == nil
        }
        let report: [String: Any] = [
            "passed": checks.count >= 24 && checks.values.allSatisfy { $0 },
            "checks": checks, "statuses": statuses, "simulator": true,
            "source": "PhoneMic, isolated iOS Simulator SecItem store and controlled faults",
            "device_pairing_used": false, "microphone_started": false
        ]
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output, options: .atomic)
    }
    // These checks are separate process launches. The harness terminates
    // immediately after each atomic result, without a background grace period.
    static func cold(_ phase: Int) async {
        let system = PairKeychain.system
        let service = PairStore.namespace + ".isolated.simulator.pairing"
        var denyNextRead = false
        var adds = 0
        var checks = [String: Bool]()
        let keychain = PairKeychain(read: { query in
            let name = query[kSecAttrService as String] as? String
            guard name == service || name == service + ".independent.v1" else { return (errSecParam, nil) }
            if denyNextRead { return (errSecAuthFailed, nil) }
            return system.read(query)
        }, add: { query in
            guard query[kSecAttrService as String] as? String == service + ".independent.v1"
                else { return errSecParam }
            adds += 1
            return system.add(query)
        })
        let audio = OfflinePadAudio()
        let mic = PhoneMic(audio: audio, diagnosticsEnabled: false, vault: PairingVault(keychain: keychain))
        func settle() async {
            for _ in 0..<500 {
                if !mic.pairingBusy { return }
                try? await Task.sleep(nanoseconds: 3_000_000)
            }
            checks["settled"] = false
        }
        func make(_ byte: String) -> Pairing {
            Pairing(host: "100.64.0.2", port: 48140, key: String(repeating: byte, count: 32), name: "Cold")
        }
        let first = make("61")
        let next = make("62")
        await settle()
        switch phase {
        case 1:
            checks["old_at_launch"] = mic.pairing?.acknowledgement == LocalFixture.pair.acknowledgement
            mic.pair(first.independentURL!.absoluteString)
            await settle()
            checks["verified_before_exit"] = mic.pairing?.acknowledgement == first.acknowledgement &&
                mic.independent && !mic.hasPendingPair && adds == 1
        case 2:
            checks["verified_survives_exit"] = mic.pairing?.acknowledgement == first.acknowledgement && mic.independent
            denyNextRead = true
            mic.pair(next.independentURL!.absoluteString)
            await settle()
            checks["pending_before_exit"] = mic.pairing?.acknowledgement == first.acknowledgement &&
                mic.hasPendingPair && adds == 1 && mic.pairingFailure == PairingFailure(.verify, errSecAuthFailed)
        case 3:
            checks["pending_survives_exit_not_active"] = mic.hasPendingPair && mic.independent &&
                mic.pairing?.acknowledgement == first.acknowledgement
            mic.verifyNewPairing()
            await settle()
            checks["verify_after_relaunch_no_add"] = mic.pairing?.acknowledgement == next.acknowledgement &&
                mic.independent && !mic.hasPendingPair && adds == 0
            mic.recoverPairing(original: true)
            await settle()
            checks["return_to_old"] = mic.pairing?.acknowledgement == LocalFixture.pair.acknowledgement &&
                !mic.independent && adds == 0
        default: return
        }
        checks["no_microphone_or_wire"] = audio.starts == 0 && !mic.active && !mic.sending
        let evidence: [String: Any] = ["passed": checks.values.allSatisfy { $0 }, "checks": checks]
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cold-\(phase).json")
        try? JSONSerialization.data(withJSONObject: evidence).write(to: url, options: .atomic)
    }

}
#endif
