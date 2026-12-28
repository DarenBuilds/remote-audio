#if PAIRING_SIMULATOR && targetEnvironment(simulator)
import SwiftUI
import Security
import CryptoKit

// Frozen build-11 Codable fields and acknowledgement. A source distribution
// must be able to run this migration test without the maintainer's Git history.
private struct Pairing: Codable {
    var host: String
    var port: UInt16 = 48139
    var key: String
    var name: String = "Mac"
    var acknowledgement: String { Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString() }
}

// Install this build-11 fixture first and again after the in-place update.
// It knows only the synthetic simulator service. No production store code.
@main struct LegacyPad: App {
    var body: some Scene {
        WindowGroup { Text("模拟器升级验证").task { run() } }
    }
    func run() {
        let seed = CommandLine.arguments.contains("--seed-isolated")
        guard seed || CommandLine.arguments.contains("--verify-isolated") else { return }
        let fixture = Pairing(host: "100.64.0.2", port: 48140, key: String(repeating: "57", count: 32),
                              name: "Offline Mac")
        let service = "org.example.remoteaudio.isolated.simulator.pairing"
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: "primary"]
        let prefs = UserDefaults.standard
        let ack = "RemoteMic.pairingAcknowledgedKey"
        let status: OSStatus
        var matches = false
        var checks = [String: Bool]()
        if seed {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            query[kSecValueData as String] = try! encoder.encode(fixture)
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
            if status == errSecSuccess {
                prefs.set(fixture.acknowledgement, forKey: ack)
                // Build 11 writes only this acknowledgement when pairing.
                matches = prefs.synchronize() && prefs.string(forKey: ack) == fixture.acknowledgement
            }
        } else {
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var output: CFTypeRef?
            status = SecItemCopyMatching(query as CFDictionary, &output)
            if let data = output as? Data, let saved = try? JSONDecoder().decode(Pairing.self, from: data) {
                checks["untouched_original"] = saved.acknowledgement == fixture.acknowledgement &&
                    saved.host == fixture.host && saved.port == fixture.port
                checks["original_ack"] = prefs.string(forKey: ack) == fixture.acknowledgement
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                checks["initial_marker"] = FileManager.default.fileExists(atPath: docs.appendingPathComponent("simulator-seed.json").path)
                checks["next_marker"] = FileManager.default.fileExists(atPath: docs.appendingPathComponent("pairing-check.json").path)
                let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                let index = directory.appendingPathComponent("org.example.remoteaudio")
                    .appendingPathComponent("pair-selection-v2/primary.json")
                checks["selection_persisted"] = FileManager.default.fileExists(atPath: index.path)
                matches = checks.values.allSatisfy { $0 }
            }
        }
        let result: [String: Any] = ["passed": status == errSecSuccess && matches, "status": status, "seed": seed, "checks": checks]
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(seed ? "simulator-seed.json" : "simulator-revert.json")
        try? JSONSerialization.data(withJSONObject: result).write(to: url, options: .atomic)
    }
}
#endif
