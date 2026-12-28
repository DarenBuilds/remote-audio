#if DUPLEX_TESTS
import Foundation
import CoreAudio
import Darwin

// File-backed simulated input: both processes see the same external choice.
// This executable is linked without the Core Audio property setter.
private final class DiskModel: InputHardware {
    let root: URL
    let local = InputDevice(id: 7, uid: "fixture-origin", name: "mock", role: .local)
    let usb = InputDevice(id: 11, uid: "fixture-usb", name: "mock", role: .other, transport: kAudioDeviceTransportTypeUSB)
    let remote = InputDevice(id: 8, uid: "BlackHole2ch_UID", name: "mock", role: .remote)
    let other = InputDevice(id: 9, uid: "fixture-other", name: "mock", role: .other)
    var state: URL { root.appendingPathComponent("input") }
    var record: URL { root.appendingPathComponent("guard.json") }
    var missing: URL { root.appendingPathComponent("missing") }
    init(_ folder: URL) { root = folder }
    func read() -> InputSnapshot {
        let value = (try? String(contentsOf: state, encoding: .utf8)) ?? "7"
        let choices = FileManager.default.fileExists(atPath: missing.path) ? [remote, other] : [local, remote, other, usb]
        return InputSnapshot(current: UInt32(value) ?? 0, devices: choices)
    }
    func select(_ device: InputDevice) throws {
        try String(device.id).write(to: state, atomically: true, encoding: .utf8)
    }
    func observe(_ changed: @escaping () -> Void) {}
}

@main enum GuardCheck {
    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 4 {
            let device = DiskModel(URL(fileURLWithPath: args[3]))
            if args[1] == InputWatch.command, let token = UUID(uuidString: args[2]) {
                InputWatch.watch(token: token, at: device.record, hardware: device)
                return
            }
            guard args[1] == "owner" else { exit(2) }
            let mode = args[2]
            let origin = mode == "usb" ? device.usb : device.local
            try device.select(origin)
            let helper = InputWatch(url: device.record, arguments: [args[3]])
            try helper.prepare(for: origin) { ready in
                guard ready, helper.alive else { exit(3) }
                do {
                    try device.transition(from: origin, to: device.remote)
                    if mode == "override" { try device.select(device.other) }
                    if mode == "unplug" { try Data().write(to: device.missing) }
                    if mode == "clean" {
                        try device.transition(from: device.remote, to: origin)
                        helper.disarm()
                    }
                    // Exit just this short-lived test owner, with no cleanup.
                    // Never signal or inspect any running app.
                    Darwin._exit(0)
                } catch { exit(4) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(5) }
            dispatchMain()
        }
        guard args.count == 1 else { exit(6) }
        let folder = URL(fileURLWithPath: "build/OneTouch/guard-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var cases = [String: Bool]()
        for (mode, expected) in [("crash", 7), ("usb", 11), ("override", 9), ("unplug", 8), ("clean", 7)] {
            let dir = folder.appendingPathComponent(mode)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let parent = Process()
            parent.executableURL = Bundle.main.executableURL
            parent.arguments = ["owner", mode, dir.path]
            try parent.run()
            parent.waitUntilExit()
            let device = DiskModel(dir)
            for _ in 0..<120 {
                if !FileManager.default.fileExists(atPath: device.record.path) { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
            cases[mode] = parent.terminationStatus == 0 && device.read().current == UInt32(expected) &&
                !FileManager.default.fileExists(atPath: device.record.path)
        }
        let device = DiskModel(folder)
        let now = Date().timeIntervalSince1970
        func write(owner: Int32, age: Double) throws {
            try device.select(device.remote)
            let record = InputClaim(token: UUID(), owner: owner, origin: device.local.fingerprint, created: now - age)
            try JSONEncoder().encode(record).write(to: device.record, options: .atomic)
        }
        try write(owner: getpid(), age: 10)
        cases["live_owner"] = InputWatch.recover(at: device.record, hardware: device) == .occupied &&
            device.read().selected == device.remote
        cases["wrong_token"] = InputWatch.recover(at: device.record, hardware: device, token: UUID()) == .none &&
            device.read().selected == device.remote
        // This PID is outside the valid process range. Signal zero is used
        // solely to check absence when testing the last-resort relaunch path.
        try write(owner: Int32.max, age: 10)
        cases["relaunch"] = InputWatch.recover(at: device.record, hardware: device) == .restored &&
            device.read().selected == device.local
        try write(owner: Int32.max, age: 100000)
        cases["stale_record"] = InputWatch.recover(at: device.record, hardware: device) == .needsHelp &&
            device.read().selected == device.remote
        let pass = cases.values.allSatisfy { $0 }
        let report: [String: Any] = ["passed": pass, "checks": cases, "hardware_write": false,
                                     "method": "separate real processes, file-backed simulated inputs"]
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
            .write(to: URL(fileURLWithPath: "artifacts/duplex-guard.json"), options: .atomic)
        print("Guard checks", cases.count, "failed", cases.filter { !$0.value }.keys.sorted())
        if !pass { exit(1) }
    }
}
#endif
