import Foundation
import Darwin

// The watcher is the same signed executable in a narrowly scoped mode. It
// does not create NSApplication, a network listener, a tap or any audio I/O.
// It lives only while this app owns an automatic BlackHole selection.
protocol InputGuard: AnyObject {
    var alive: Bool { get }
    func prepare(for input: InputDevice, ready: @escaping (Bool) -> Void) throws
    func disarm()
}

struct InputClaim: Codable, Equatable {
    let token: UUID
    let owner: Int32
    let origin: String
    let created: TimeInterval
}

final class InputWatch: InputGuard {
    static let command = "--guard-call-input"
    static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(PairStore.namespace).appendingPathComponent("owned-input.json")
    private let url: URL
    private let extra: [String]
    private var claim: InputClaim?
    private var child: Process?
    private var control: Pipe?
    var alive: Bool { child?.isRunning == true && claim != nil }

    init(url: URL = InputWatch.file, arguments: [String] = []) {
        self.url = url
        self.extra = arguments
    }

    private static func load(_ url: URL) -> InputClaim? {
        guard let data = try? Data(contentsOf: url), data.count <= 2048,
              let claim = try? JSONDecoder().decode(InputClaim.self, from: data),
              claim.owner > 1, claim.origin.count == 44 else { return nil }
        return claim
    }

    private static func remove(_ record: InputClaim, at url: URL) {
        guard load(url) == record else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func prepare(for input: InputDevice, ready: @escaping (Bool) -> Void) throws {
        guard claim == nil, input.restorable, let binary = Bundle.main.executableURL else {
            throw MicError.message("无法保护原输入，未执行切换")
        }
        let record = InputClaim(token: UUID(), owner: getpid(), origin: input.fingerprint,
                                created: Date().timeIntervalSince1970)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Exclusive creation prevents a second instance taking the first
        // one's lease. The record contains no device name, UID, audio or PSK.
        try JSONEncoder().encode(record).write(to: url, options: .withoutOverwriting)
        claim = record
        let command = Process()
        command.executableURL = binary
        command.arguments = [Self.command, record.token.uuidString] + extra
        let inputPipe = Pipe(), signal = Pipe()
        command.standardInput = inputPipe
        command.standardOutput = signal
        command.standardError = FileHandle.nullDevice
        do { try command.run() } catch { disarm(); throw error }
        control = inputPipe
        child = command
        let read = signal.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let response = try? read.read(upToCount: 1)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.claim == record else { return }
                ready(response == Data([1]) && self.alive && Self.load(self.url) == record)
            }
        }
    }

    func disarm() {
        if let claim { Self.remove(claim, at: url) }
        claim = nil
        try? control?.fileHandleForWriting.close()
        control = nil
        child = nil
    }

    // macOS closes the parent's pipe if it exits, even on a crash. A normal
    // restoration has already removed the matching record before closing.
    static func watch(token: UUID, at url: URL = file, hardware: InputHardware) {
        guard let record = load(url), record.token == token, record.owner == getppid() else { return }
        do {
            try FileHandle.standardOutput.write(contentsOf: Data([1]))
            _ = try FileHandle.standardInput.readToEnd()
        } catch { return }
        guard load(url) == record else { return }
        for _ in 0..<30 {
            if getppid() != record.owner { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard getppid() != record.owner else { return }
        _ = recover(at: url, hardware: hardware, token: token)
    }

    enum Result: String { case none, occupied, restored, untouched, needsHelp }
    @discardableResult
    static func recover(at url: URL = file, hardware: InputHardware, token: UUID? = nil) -> Result {
        guard let record = load(url), token == nil || token == record.token else { return .none }
        // Signal 0 only checks whether the recorded process still exists.
        if token == nil && (Darwin.kill(record.owner, 0) == 0 || errno != ESRCH) { return .occupied }
        let current = hardware.read()
        guard let remote = current.selected else { return .needsHelp }
        guard remote.role == .remote else { remove(record, at: url); return .untouched }
        let age = Date().timeIntervalSince1970 - record.created
        guard token != nil || (0...86400).contains(age),
              let original = current.devices.first(where: { $0.restorable && $0.fingerprint == record.origin }) else {
            remove(record, at: url)
            return .needsHelp
        }
        guard load(url) == record else { return .none }
        do {
            try hardware.transition(from: remote, to: original)
            for _ in 0..<10 {
                let selected = hardware.read().selected
                if selected?.fingerprint == original.fingerprint {
                    remove(record, at: url)
                    return .restored
                }
                if let selected, selected.role != .remote {
                    remove(record, at: url)
                    return .untouched
                }
                Thread.sleep(forTimeInterval: 0.04)
            }
        } catch { return .needsHelp }
        return .needsHelp
    }
}
