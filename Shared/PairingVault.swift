import Foundation
import Security
import CryptoKit

// The only credential operations are an exact read and an add. Original
// items are never updated, deleted, moved or returned to a QR renderer.
struct PairKeychain {
    typealias Query = [String: Any]
    var read: (Query) -> (OSStatus, Data?)
    var add: (Query) -> OSStatus

    #if PAIRING_ISOLATED
    static let system = PairKeychain(read: { _ in fatalError("inject a test store") },
                                     add: { _ in fatalError("inject a test store") })
    #else
    static let system = PairKeychain(read: { query in
        var output: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &output)
        return (status, status == errSecSuccess ? output as? Data : nil)
    }, add: { query in
        SecItemAdd(query as CFDictionary, nil)
    })
    #endif
}

struct PairingFailure: LocalizedError, Equatable {
    enum Stage: String { case selection, storage, read, decode, add, verify, address, pending }
    let stage: Stage
    let code: OSStatus
    init(_ stage: Stage, _ code: OSStatus) { self.stage = stage; self.code = code }
    var errorDescription: String? {
        if stage == .storage { return "未能保存本机配对选择，请检查可用空间。原记录未改动" }
        if stage == .pending { return "上次的新配对尚未核实，请先重试验证或放弃重试" }
        if stage == .selection { return "未能确认上次的配对，请手动恢复原配对" }
        if stage == .address { return "请检查本机的 Tailscale 私网地址" }
        if stage == .decode { return "配对数据无效，原记录已保留" }
        if stage == .verify { return "新配对尚未验证（\(code)），原配对未变" }
        if stage == .add { return "未能新增独立配对（\(code)），原配对未变" }
        switch code {
        case errSecAuthFailed: return "系统未允许读取配对（-25293），原记录已保留"
        case errSecInteractionNotAllowed: return "系统暂时无法询问授权（-25308），请回到应用后重试"
        case errSecItemNotFound: return "系统未返回配对（-25300），没有改动原记录"
        case errSecUserCanceled: return "已取消授权，原配对未变"
        case errSecMissingEntitlement: return "系统拒绝了应用的钥匙串权限（-34018），请核对签名版本"
        default: return "读取配对失败（\(code)），原记录已保留"
        }
    }
}

final class PairingVault {
    // Only opaque record locators, comparison digests and an optional
    // address correction are stored outside Keychain. No pairing URLs.
    private struct Choice: Codable {
        let account: String
        let item: UUID?
        let expected: String
        var payloadDigest: String?
        var correctedHost: String?
        var disabled: Bool = false
    }

    enum Action {
        case current
        case original
        case create(Pairing)
        case verify
    }

    private struct Index: Codable {
        var selected: Choice?
        var pending: Choice?
    }
    // A force-quit can precede the preferences daemon's deferred flush.
    // Commit the selected and pending locators in a single atomic replacement.
    // Cache the small index so UI meter redraws never read from disk.
    private let directory: URL
    private let lock = NSLock()
    private var indices = [String: Index]()
    static var directoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(PairStore.namespace).appendingPathComponent("pair-selection-v2")
    }
    private let keychain: PairKeychain
    private let service: String
    private let addresses: () -> [String]
    private let worker = DispatchQueue(label: "voicebridge.pairing", qos: .userInitiated)

    init(directory: URL = PairingVault.directoryURL, keychain: PairKeychain = .system,
         addresses: @escaping () -> [String] = DuplexAddress.localAddresses) {
        self.addresses = addresses
        self.directory = directory
        self.keychain = keychain
        #if PAIRING_SIMULATOR && targetEnvironment(simulator)
        service = PairStore.namespace + ".isolated.simulator.pairing"
        #else
        service = PairStore.service
        #endif
    }

    static func valid(_ p: Pairing) -> Bool {
        p.key.utf8.count == 64 && p.key.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        } && p.secret?.count == 32 && p.port == DuplexAddress.port && DuplexAddress.isTailnet(p.host)
    }

    private func checked(_ account: String) throws {
        guard account == "primary" || account == "phone-v1" else { throw PairingFailure(.selection, errSecParam) }
    }

    private func location(_ account: String) -> URL {
        directory.appendingPathComponent(account + ".json")
    }

    private func valid(_ saved: Choice, for account: String) -> Bool {
        guard saved.account == account, Data(base64Encoded: saved.expected)?.count == 32,
              saved.correctedHost.map(DuplexAddress.isTailnet) != false else { return false }
        if saved.item == nil { return saved.payloadDigest == nil }
        return saved.payloadDigest.flatMap({ Data(base64Encoded: $0) })?.count == 32
    }

    private func index(_ account: String) throws -> Index {
        try checked(account)
        return try lock.withLock {
            if let cached = indices[account] { return cached }
            let state: Index
            do {
                let data = try Data(contentsOf: location(account))
                guard data.count <= 8192,
                      let saved = try? JSONDecoder().decode(Index.self, from: data),
                      saved.selected.map({ valid($0, for: account) }) != false,
                      saved.pending.map({ valid($0, for: account) && $0.item != nil }) != false else {
                    throw PairingFailure(.selection, errSecDecode)
                }
                state = saved
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                state = Index()
            } catch { throw PairingFailure(.selection, errSecDecode) }
            indices[account] = state
            return state
        }
    }

    private func commit(_ state: Index, account: String) throws {
        try checked(account)
        try lock.withLock {
            do {
                let data = try JSONEncoder().encode(state)
                let manager = FileManager.default
                try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                let attrs = try manager.attributesOfItem(atPath: directory.path)
                guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                    throw PairingFailure(.storage, errSecNotAvailable)
                }
                #if os(iOS)
                var folder = directory
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try folder.setResourceValues(flags)
                try data.write(to: location(account), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try data.write(to: location(account), options: .atomic)
                #endif
                indices[account] = state
            } catch { throw PairingFailure(.storage, errSecNotAvailable) }
        }
    }

    private func choice(_ account: String, pending: Bool = false) throws -> Choice? {
        let state = try index(account)
        return pending ? state.pending : state.selected
    }

    private func remember(_ saved: Choice, pending: Bool = false, verified: Bool = false,
                          explicitRecovery: Bool = false) throws {
        var state: Index
        do { state = try index(saved.account) }
        catch {
            guard explicitRecovery else { throw error }
            state = Index()
        }
        if pending { state.pending = saved }
        else {
            state.selected = saved
            if verified { state.pending = nil }
        }
        try commit(state, account: saved.account)
    }

    func needsReselection(_ account: String) -> Bool { (try? index(account)) == nil }

    func shouldResume(_ account: String) -> Bool {
        // On upgrade, the first legacy read must originate from a user action.
        guard let binding = try? choice(account) else { return false }
        return !binding.disabled
    }

    func independent(_ account: String) -> Bool {
        (try? choice(account))?.item != nil
    }

    func hasPending(_ account: String) -> Bool { (try? index(account))?.pending != nil }

    // Discard only the unverified locator after explicit abandonment or a
    // failed add. Do not touch the active selection or any credential.
    func dismissPending(_ account: String) throws {
        var state = try index(account)
        guard state.pending != nil else { return }
        state.pending = nil
        try commit(state, account: account)
    }

    private func query(account: String, item: UUID?) -> PairKeychain.Query {
        // Match the original generic-password, service and account exactly.
        // Native macOS defaults to the existing file-based keychain. Do not
        // change the search list, access groups, ACL or keychain implementation.
        let selectedService = item == nil ? service : service + ".independent.v1"
        let name = item.map { account + "." + $0.uuidString } ?? account
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: selectedService,
                kSecAttrAccount as String: name]
    }

    private func fetch(account: String, saved: Choice?, verifying: Bool = false) throws -> Pairing {
        var attributes = query(account: account, item: saved?.item)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        let (code, data) = keychain.read(attributes)
        guard code == errSecSuccess else { throw PairingFailure(verifying ? .verify : .read, code) }
        guard let data, data.count <= 8192,
              saved?.item == nil || saved?.payloadDigest == Data(SHA256.hash(data: data)).base64EncodedString(),
              var paired = try? JSONDecoder().decode(Pairing.self, from: data),
              Self.valid(paired), saved == nil || saved?.expected == paired.acknowledgement else {
            throw PairingFailure(verifying ? .verify : .decode, errSecDecode)
        }
        if let host = saved?.correctedHost {
            guard DuplexAddress.isTailnet(host) else { throw PairingFailure(.address, errSecParam) }
            paired.host = host
        }
        return paired
    }

    // Call from the serial worker. Synchronous entry is also used by tests.
    func perform(_ action: Action, account: String) throws -> Pairing {
        try checked(account)
        switch action {
        case .current, .original:
            let saved: Choice?
            let explicit: Bool
            if case .original = action { saved = nil; explicit = true }
            else { saved = try choice(account); explicit = false }
            let p = try fetch(account: account, saved: saved)
            var selected = saved ?? Choice(account: account, item: nil, expected: p.acknowledgement)
            if saved == nil || selected.disabled {
                selected.disabled = false
                try remember(selected, explicitRecovery: explicit)
            }
            return p
        case .create(let pairing):
            guard !hasPending(account) else { throw PairingFailure(.pending, errSecDuplicateItem) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard Self.valid(pairing), let data = try? encoder.encode(pairing),
                  data.count <= 8192 else { throw PairingFailure(.decode, errSecDecode) }
            let id = UUID()
            let candidate = Choice(account: account, item: id, expected: pairing.acknowledgement,
                                   payloadDigest: Data(SHA256.hash(data: data)).base64EncodedString())
            var attributes = query(account: account, item: id)
            attributes[kSecValueData as String] = data
            #if os(iOS)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            // Stage the new locator before adding. Interrupted work cannot
            // promote an unverified credential or silently repeat an add.
            try remember(candidate, pending: true)
            let status = keychain.add(attributes)
            guard status == errSecSuccess else {
                try? dismissPending(account)
                throw PairingFailure(.add, status)
            }
            return try verify(candidate, account: account)
        case .verify:
            guard let saved = try choice(account, pending: true) else {
                throw PairingFailure(.selection, errSecItemNotFound)
            }
            return try verify(saved, account: account)
        }
    }

    private func verify(_ saved: Choice, account: String) throws -> Pairing {
        let result = try fetch(account: account, saved: saved, verifying: true)
        try remember(saved, verified: true)
        return result
    }

    func execute(_ action: Action, account: String, completion: @escaping (Result<Pairing, PairingFailure>) -> Void) {
        worker.async {
            let result: Result<Pairing, PairingFailure>
            do { result = .success(try self.perform(action, account: account)) }
            catch let problem as PairingFailure { result = .failure(problem) }
            catch { result = .failure(PairingFailure(.selection, errSecDecode)) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // Host-only corrections must never rewrite an existing credential.
    func correctAddress(_ host: String, for pairing: Pairing, account: String) throws {
        guard addresses().contains(host), var saved = try choice(account),
              !saved.disabled, saved.expected == pairing.acknowledgement else {
            throw PairingFailure(.address, errSecParam)
        }
        if pairing.host == host { return }
        saved.correctedHost = host
        try remember(saved)
    }

    func deactivate(_ account: String) throws {
        guard var saved = try choice(account) else { return }
        saved.disabled = true
        try remember(saved)
    }
}
