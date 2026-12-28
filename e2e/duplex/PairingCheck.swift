#if PAIRING_CHECK && PAIRING_ISOLATED && DUPLEX_TESTS
import Foundation
import Security
import AppKit
import CoreImage
import Vision

// The build script also rejects every binary containing a SecItem entry
// point or the HAL device setter. Only synthetic credentials enter this store.
private final class MemoryPairs {
    typealias Query = PairKeychain.Query
    var records = [String: Data]()
    var readNames = [String]()
    var addNames = [String]()
    var readError: OSStatus?
    var addError: OSStatus?
    var alteredRead: Data?
    var badQuery = false
    var onMain = false
    let legacy = "org.example.remoteaudio.pairing"
    var independent: String { legacy + ".independent.v1" }

    var keychain: PairKeychain {
        PairKeychain(read: { self.read($0) }, add: { self.add($0) })
    }

    private func inspect(_ query: Query, adding: Bool) -> String {
        let item = query[kSecAttrAccount as String] as? String ?? ""
        let service = query[kSecAttrService as String] as? String ?? ""
        let parts = item.components(separatedBy: ".")
        var allowed: Set<String> = [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String]
        if adding { allowed.insert(kSecValueData as String) }
        else { allowed.formUnion([kSecReturnData as String, kSecMatchLimit as String]) }
        let target = ["primary", "phone-v1"].contains(parts.first ?? "") &&
            ((parts.count == 1 && !adding && service == legacy) ||
             (parts.count == 2 && service == independent && UUID(uuidString: parts[1]) != nil))
        badQuery = badQuery || !target || Set(query.keys) != allowed ||
            query[kSecClass as String] as? String != kSecClassGenericPassword as String
        onMain = onMain || Thread.isMainThread
        return item
    }

    private func read(_ query: Query) -> (OSStatus, Data?) {
        let item = inspect(query, adding: false)
        badQuery = badQuery || query[kSecReturnData as String] as? Bool != true ||
            query[kSecMatchLimit as String] as? String != kSecMatchLimitOne as String
        readNames.append(item)
        if let readError { return (readError, nil) }
        if let alteredRead { return (errSecSuccess, alteredRead) }
        if let data = records[item] { return (errSecSuccess, data) }
        return (errSecItemNotFound, nil)
    }

    private func add(_ query: Query) -> OSStatus {
        let item = inspect(query, adding: true)
        addNames.append(item)
        if let addError { return addError }
        if records[item] != nil { return errSecDuplicateItem }
        guard let value = query[kSecValueData as String] as? Data else { return errSecParam }
        records[item] = value
        return errSecSuccess
    }
}

@main enum PairingCheck {
    @MainActor static func main() throws {
        let suite = "test.pairing." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: folder) }
        let savedIndex = folder.appendingPathComponent("primary.json")
        var outcomes = [String: Bool]()
        func check(_ name: String, _ value: Bool) {
            precondition(outcomes[name] == nil)
            outcomes[name] = value
            print(value ? "PASS" : "FAIL", name)
            fflush(stdout)
        }
        let host = "100.64.0.2"
        let changed = "100.64.0.3"
        let old = Pairing(host: host, port: 48140, key: LocalFixture.pair.key, name: "Offline Mac")
        let second = Pairing(host: host, port: 48140, key: String(repeating: "21", count: 32), name: "Second")
        let original = try JSONEncoder().encode(old)
        let phoneData = try JSONEncoder().encode(second)
        let store = MemoryPairs()
        store.records = ["primary": original, "phone-v1": phoneData]
        let vault = PairingVault(directory: folder, keychain: store.keychain, addresses: { [host, changed] })
        let sink = OfflineMicSink()
        let stats = SimCapture.Stats()
        let controller = ReturnController { SimCapture(stats) }
        let inputs = OfflineInputs()
        let guardMock = OfflineGuard()
        func loopback(_ p: Pairing) -> Pairing {
            var value = p
            value.host = "127.0.0.1"
            value.port = 55433
            return value
        }
        let receiver = Receiver(output: sink, assistant: controller, deviceList: { [OfflineMicSink.device] },
            makeListener: { try LocalFixture.listener(loopback($0)) }, allowPeer: LocalFixture.allow,
            diagnostics: false, vault: vault, pairingAddresses: { [host] })
        let menu = InputSwitch(hardware: inputs, remoteState: receiver.inputState)
        let one = OneTouch(receiver: receiver, inputs: menu, hardware: inputs,
                           protector: guardMock, defaults: prefs, systemWide: false, automatic: false)
        func wait(_ timeout: Double = 2, until done: () -> Bool) {
            let limit = Date().addingTimeInterval(timeout)
            while !done() && Date() < limit {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.006))
            }
        }
        func settled() { wait { !receiver.pairingBusy } }
        func exercise(_ client: Client, _ duration: Double) {
            let until = Date().addingTimeInterval(duration)
            wait(duration + 0.3) {
                client.pump()
                one.tick()
                return Date() >= until
            }
        }
        func grant(_ p: Pairing) {
            one.enable(confirmedOrigin: inputs.local.fingerprint, confirmedApp: controller.selected,
                       confirmedPair: p.acknowledgement)
        }
        func call(_ p: Pairing, prefix: String) throws {
            grant(p)
            wait { receiver.status == "等待连接" }
            check(prefix + "_listening", receiver.active && one.enabled && !one.ownsInput && !sink.active)
            let client = try Client(loopback(p))
            exercise(client, 0.33)
            check(prefix + "_handshake_alone_no_capture", client.accepted && receiver.connected &&
                  !one.ownsInput && stats.inUse == 0)
            client.volume = TestSignal.microphone
            exercise(client, 1.48)
            check(prefix + "_audio_switches_simulated_device", one.ownsInput && inputs.selected == inputs.remote &&
                  guardMock.alive && sink.meter.uplinkOnly)
            check(prefix + "_confirmed_assistant_replies", stats.inUse == 1 && client.decoded > 7)
            client.end()
            exercise(client, 0.44)
            check(prefix + "_stop_returns_to_origin", !one.ownsInput && !guardMock.alive && stats.inUse == 0 &&
                  inputs.selected == inputs.local && receiver.active && !receiver.connected)
            receiver.mainButton()
            check(prefix + "_manual_stop", !receiver.active && !receiver.connected && receiver.canChangePair)
        }

        receiver.resumeConfirmedPairing()
        try PreviewRenderer.render("pair-upgrade", receiver: receiver, menu: menu, auto: one)
        check("upgrade_does_not_read_without_action", store.readNames.isEmpty && receiver.mainAction == "恢复原配对")
        check("upgrade_no_autostart", !receiver.active && !one.enabled && !controller.armed && inputs.writes == 0)
        check("open_address_is_read_only", receiver.suggestedHost == host && store.addNames.isEmpty)
        receiver.updateHost(host)
        receiver.start()
        check("unpaired_start_and_edit_inert", store.readNames.isEmpty && store.addNames.isEmpty && !receiver.active)
        let codes = [errSecAuthFailed, errSecInteractionNotAllowed, errSecMissingEntitlement,
                     errSecItemNotFound, errSecUserCanceled, errSecNotAvailable]
        for code in codes {
            let previous = store.readNames.count
            store.readError = code
            receiver.mainButton()
            receiver.mainButton()
            receiver.selectSlot(.phone)
            receiver.updateHost(host)
            receiver.createIndependentPairing(host)
            settled()
            check("read_error_\(code)", receiver.pairingFailure == PairingFailure(.read, code) &&
                  receiver.pairing == nil && receiver.slot == .tablet && !one.enabled && !receiver.active)
            receiver.updateHost(host)
            receiver.resumeConfirmedPairing()
            check("no_fallback_or_duplicate_\(code)", store.readNames.count == previous + 1 &&
                  store.readNames.last == "primary" && store.addNames.isEmpty && !vault.shouldResume("primary"))
            if code == errSecAuthFailed {
                try PreviewRenderer.render("pair-denied", receiver: receiver, menu: menu, auto: one)
            }
        }
        store.readError = nil
        var stalePort = old
        stalePort.port = 48139
        var publicRoute = old
        publicRoute.host = "203.0.113.8"
        var badSecret = old
        badSecret.key = String(repeating: "x", count: 64)
        let malformed = [Data([0xff]), Data(repeating: 1, count: 8193), try JSONEncoder().encode(stalePort),
                         try JSONEncoder().encode(publicRoute), try JSONEncoder().encode(badSecret)]
        for (index, data) in malformed.enumerated() {
            store.alteredRead = data
            receiver.mainButton()
            settled()
            check("decode_rejected_\(index)", receiver.pairingFailure?.stage == .decode &&
                  receiver.pairing == nil && store.addNames.isEmpty && !vault.shouldResume("primary"))
        }
        store.alteredRead = nil
        receiver.mainButton()
        settled()
        check("original_recovers_by_main_action", receiver.pairing?.acknowledgement == old.acknowledgement &&
              receiver.mainAction == "开始通话" && receiver.pairingFailure == nil && !one.enabled && !receiver.active)
        try PreviewRenderer.render("pair-restored", receiver: receiver, menu: menu, auto: one)
        check("original_selection_pinned", vault.shouldResume("primary") && !receiver.isIndependent)
        receiver.showIndependentCode()
        check("original_never_shown_as_code", receiver.pairingCode == nil)
        receiver.updateHost(host)
        receiver.updateHost("203.0.113.1")
        check("address_validation", receiver.pairing?.host == host && store.addNames.isEmpty)
        receiver.updateHost(changed)
        check("address_only_preference", receiver.pairing?.host == changed && store.records["primary"] == original &&
              store.addNames.isEmpty)
        receiver.updateHost(host)
        try call(old, prefix: "recovered")

        let afterOriginal = store.readNames.count
        receiver.selectSlot(.phone)
        check("other_slot_waits_for_user", !one.enabled && receiver.pairing == nil && store.readNames.count == afterOriginal)
        receiver.mainButton()
        settled()
        check("second_slot_isolated", receiver.pairing?.acknowledgement == second.acknowledgement &&
              store.readNames.last == "phone-v1" && !one.enabled && !receiver.active)
        receiver.selectSlot(.tablet)
        settled()
        check("same_credential_grant_restored", receiver.pairing?.acknowledgement == old.acknowledgement &&
              receiver.pairing?.host == host && one.enabled && !receiver.active && !one.listening)
        receiver.createIndependentPairing("100.64.0.4")
        check("nonlocal_host_no_add", store.addNames.isEmpty)
        for code in [errSecAuthFailed, errSecDuplicateItem, errSecInteractionNotAllowed, errSecMissingEntitlement] {
            let count = store.addNames.count
            store.addError = code
            receiver.createIndependentPairing(host)
            settled()
            check("failed_add_retains_binding_\(code)", receiver.pairingFailure == PairingFailure(.add, code) &&
                  receiver.pairing?.acknowledgement == old.acknowledgement && one.enabled && !receiver.isIndependent &&
                  store.addNames.count == count + 1 && receiver.pairingCode == nil && !receiver.hasUnverifiedPair)
        }
        store.addError = nil
        store.readError = errSecAuthFailed
        receiver.createIndependentPairing(host)
        receiver.selectSlot(.phone)
        grant(old)
        settled()
        check("readback_refusal_keeps_original", receiver.hasUnverifiedPair && !receiver.isIndependent &&
              receiver.pairingFailure == PairingFailure(.verify, errSecAuthFailed) && receiver.pairingCode == nil &&
              receiver.pairing?.acknowledgement == old.acknowledgement && !receiver.active && one.enabled)
        let additions = store.addNames.count
        receiver.createIndependentPairing(host)
        receiver.verifyNewPairing()
        settled()
        check("verify_retries_same_record", store.addNames.count == additions &&
              store.readNames.last == store.addNames.last && receiver.hasUnverifiedPair)
        store.readError = nil
        store.alteredRead = original
        receiver.verifyNewPairing()
        settled()
        check("readback_mismatch_no_promotion", receiver.pairingFailure == PairingFailure(.verify, errSecDecode) &&
              receiver.hasUnverifiedPair && !receiver.isIndependent && receiver.pairingCode == nil)
        store.alteredRead = nil
        receiver.verifyNewPairing()
        settled()
        guard let fresh = receiver.pairing, let qr = receiver.pairingCode,
              let scanned = Pairing.parse(qr.absoluteString) else { throw MicError.message("test verification failed") }
        check("fresh_promotion_after_verification", !receiver.hasUnverifiedPair && receiver.isIndependent &&
              fresh.acknowledgement != old.acknowledgement && store.addNames.count == additions)
        check("versioned_qr_roundtrip", qr.host == "pair-v2" && qr.scheme == "remotemicduplex" &&
              scanned.acknowledgement == fresh.acknowledgement && scanned.host == host && scanned.port == 48140)
        let ui = ReceiverView(receiver: receiver, inputSwitch: menu, oneTouch: one)
        var recoveredFromImage = false
        if let image = ui.qrImage(qr.absoluteString), let bytes = image.tiffRepresentation,
           let code = CIImage(data: bytes) {
            // The app displays the code on white. Add the same quiet zone
            // for an in-memory camera-equivalent barcode recognition pass.
            let edge = code.extent.insetBy(dx: -32, dy: -32)
            let white = CIImage(color: .white).cropped(to: edge)
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            let vision = VNImageRequestHandler(ciImage: code.composited(over: white))
            try vision.perform([request])
            if let decoded = request.results?.first?.payloadStringValue {
                recoveredFromImage = decoded == qr.absoluteString &&
                    Pairing.parse(decoded)?.acknowledgement == fresh.acknowledgement
            }
        }
        check("ui_qr_decodes_in_memory", recoveredFromImage)
        let fromDisk = PairingVault(directory: folder, keychain: store.keychain)
        check("independent_choice_atomic", fromDisk.independent("primary") && fromDisk.shouldResume("primary") &&
              !fromDisk.hasPending("primary"))
        let metadata = try Data(contentsOf: savedIndex)
        check("index_stores_neither_url_nor_key", [old.key, second.key, fresh.key, qr.absoluteString, "remotemicduplex://"].allSatisfy {
            metadata.range(of: Data($0.utf8)) == nil
        })
        check("independent_requires_new_consent", !one.enabled && !one.listening && !receiver.active)
        grant(old)
        check("previous_consent_cannot_be_replayed", !one.enabled && !receiver.active)
        receiver.hidePairingCode()
        check("closing_hides_new_qr", receiver.pairingCode == nil)
        receiver.showIndependentCode()
        check("independent_qr_can_be_redisplayed", receiver.pairingCode?.host == "pair-v2")
        try call(scanned, prefix: "independent")
        check("listening_clears_qr", receiver.pairingCode == nil)
        store.readError = errSecAuthFailed
        receiver.recoverPairing(original: true)
        settled()
        check("failed_original_switch_retains_independent", receiver.pairingFailure?.code == errSecAuthFailed &&
              receiver.pairing?.acknowledgement == fresh.acknowledgement && receiver.isIndependent &&
              store.readNames.last == "primary")
        store.readError = nil
        receiver.recoverPairing(original: true)
        settled()
        receiver.showIndependentCode()
        check("switch_back_original_without_rewrite", !receiver.isIndependent && !one.enabled &&
              receiver.pairing?.acknowledgement == old.acknowledgement && receiver.pairingCode == nil)
        check("all_receiver_requests_off_main", !store.onMain)
        check("both_original_records_byte_identical", store.records["primary"] == original &&
              store.records["phone-v1"] == phoneData)
        check("exact_service_and_attributes", !store.badQuery && Set(store.addNames).count == additions &&
              store.addNames.allSatisfy { $0.hasPrefix("primary.") })
        let preferences = try PropertyListSerialization.data(fromPropertyList: prefs.persistentDomain(forName: suite) ?? [:],
                                                              format: .binary, options: 0)
        check("no_plaintext_secrets_or_urls_in_preferences",
              [old.key, second.key, fresh.key, "remotemicduplex://", qr.absoluteString].allSatisfy {
                  preferences.range(of: Data($0.utf8)) == nil
              })
        store.alteredRead = phoneData
        do {
            _ = try vault.perform(.current, account: "primary")
            check("changed_original_requires_reselection", false)
        } catch let issue as PairingFailure {
            check("changed_original_requires_reselection", issue.stage == .decode)
        }
        store.alteredRead = nil
        let reads = store.readNames.count
        do {
            _ = try vault.perform(.original, account: "other")
            check("invalid_slot_refused", false)
        } catch let issue as PairingFailure {
            check("invalid_slot_refused", issue.stage == .selection && store.readNames.count == reads)
        }
        store.readError = errSecInteractionNotAllowed
        _ = try? vault.perform(.create(second), account: "primary")
        let afterFirst = store.addNames.count
        do {
            _ = try vault.perform(.create(second), account: "primary")
            check("no_duplicate_create_while_pending", false)
        } catch let issue as PairingFailure {
            check("no_duplicate_create_while_pending", issue.stage == .pending && store.addNames.count == afterFirst)
        }
        store.readError = nil
        let relaunched = PairingVault(directory: folder, keychain: store.keychain)
        let retained = try relaunched.perform(.current, account: "primary")
        check("relaunch_pending_does_not_promote", relaunched.hasPending("primary") &&
              retained.acknowledgement == old.acknowledgement)
        receiver.dismissPending()
        check("abandon_keeps_selected_and_underlying_record", !vault.hasPending("primary") &&
              vault.shouldResume("primary") && store.records[store.addNames.last!] != nil)
        let resumed = PairingVault(directory: folder, keychain: store.keychain)
        check("abandoned_locator_stays_inactive_after_relaunch", !resumed.hasPending("primary") &&
              !resumed.independent("primary") && resumed.shouldResume("primary"))
        try Data([0xff]).write(to: savedIndex, options: .atomic)
        let corrupted = PairingVault(directory: folder, keychain: store.keychain)
        let other = Receiver(output: OfflineMicSink(), deviceList: { [OfflineMicSink.device] },
                             makeListener: { _ in fatalError("No listener") }, diagnostics: false,
                             vault: corrupted, pairingAddresses: { [host] })
        check("corrupt_selection_stops_autoread", !corrupted.shouldResume("primary") && other.canResetSelection)
        let beforeRetry = store.readNames.count
        other.recoverPairing()
        wait { !other.pairingBusy }
        check("invalid_preference_no_implicit_fallback", other.pairingFailure?.stage == .selection &&
              store.readNames.count == beforeRetry)
        other.recoverPairing(original: true)
        wait { !other.pairingBusy }
        check("explicit_reselection_repairs_preferences", corrupted.shouldResume("primary") &&
              other.pairingFailure == nil && store.readNames.last == "primary")
        let blocked = folder.appendingPathComponent("file-not-directory")
        try Data([1]).write(to: blocked)
        let unwritable = PairingVault(directory: blocked, keychain: store.keychain)
        let count = store.addNames.count
        do {
            _ = try unwritable.perform(.create(second), account: "primary")
            check("storage_failure_never_adds", false)
        } catch let error as PairingFailure {
            check("storage_failure_never_adds", [.selection, .storage].contains(error.stage) && store.addNames.count == count)
        }
        check("no_cross_slot_or_unintended_mutation", !store.badQuery && store.records["primary"] == original &&
              store.records["phone-v1"] == phoneData && !receiver.active && stats.starts == stats.stops &&
              stats.maxInUse == 1 && !guardMock.alive && inputs.selected == inputs.local)
        let success = outcomes.count > 49 && outcomes.values.allSatisfy { $0 }
        let report: [String: Any] = ["passed": success, "checks": outcomes,
            "scope": "Receiver main and pairing actions, injected Security statuses, synthetic DTLS/AAC sessions",
            "login_keychain_access": false, "physical_devices": false, "hardware_input_changed": false,
            "recovered_and_independent_calls": sink.sessions, "max_responders": stats.maxInUse]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/pairing-upgrade.json"), options: .atomic)
        print("Pairing checks", outcomes.count, "failed", outcomes.values.filter { !$0 }.count)
        if !success { exit(1) }
    }
}
#endif
