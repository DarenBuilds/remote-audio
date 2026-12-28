#if os(macOS) && DUPLEX_TESTS && PAIRING_ISOLATED
import AppKit
import SwiftUI

/// Exercise the real SwiftUI receiver in our own invisible window.
/// Never request macOS Accessibility permission or address another application.
@main @MainActor
struct BrandCheck {
    static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.finishLaunching()
        var checks = [String: Bool]()
        func check(_ name: String, _ ok: Bool) {
            checks[name] = ok
            print(ok ? "PASS" : "FAIL", name)
        }
        let suite = "remote-audio-ui-" + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let hardware = OfflineInputs()
        let capture = SimCapture.Stats()
        let controller = ReturnController { SimCapture(capture) }
        let receiver = Receiver(pairing: LocalFixture.pair, output: OfflineMicSink(), assistant: controller,
            deviceList: { [OfflineMicSink.device] }, makeListener: LocalFixture.listener,
            allowPeer: LocalFixture.allow, diagnostics: false)
        let inputs = InputSwitch(hardware: hardware, remoteState: receiver.inputState)
        let call = OneTouch(receiver: receiver, inputs: inputs, hardware: hardware, protector: OfflineGuard(),
                            defaults: prefs, automatic: false)
        defer { call.shutdown() }
        let menu = InputMenuController(model: inputs, receiver: receiver, call: call, install: false) {}
        var settingsRequested = false
        menu.showSettings = { settingsRequested = true }
        let entries = menu.makeMenu()
        let settings = entries.indexOfItem(withTitle: "通话设置与诊断…")
        if settings >= 0 { entries.performActionForItem(at: settings) }
        check("settings_accessible_through_menu", settingsRequested)
        check("product_menu_labels", entries.indexOfItem(withTitle: "打开 Remote Audio") >= 0 &&
              entries.indexOfItem(withTitle: "退出 Remote Audio") >= 0)
        let view = NSHostingView(rootView: ReceiverView(receiver: receiver, inputSwitch: inputs, oneTouch: call))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 320, height: 220),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        // Keep this process non-activating and the test window fully invisible.
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        window.appearance = NSAppearance(named: .darkAqua)
        func layout() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        }
        func audit(_ state: String, button: String) -> CGRect? {
            layout()
            let size = view.fittingSize
            let controls = CallLayout.elements
            let primary = controls["connect-or-restore"]
            let pair = controls["pairing"]
            let status = controls["call-status"]
            print(state, Int(size.width), Int(size.height), controls)
            check(state + "_fits", size.width == 320 && size.height >= 220 && size.height <= 260)
            check(state + "_name", controls["product-name"]?.label == "Remote Audio")
            check(state + "_pairing", pair?.label == "配对与恢复" && (pair?.frame.midX ?? 0) > 260)
            check(state + "_status", status?.label.isEmpty == false)
            check(state + "_primary", primary?.label == button)
            check(state + "_no_debug_details", controls.values.allSatisfy {
                !$0.label.contains("BlackHole") && !$0.label.contains("版本") && !$0.label.contains("诊断")
            })
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1)
            let frames = controls.values.map { $0.frame }
            check(state + "_bounded", frames.count == 4 && frames.allSatisfy { !$0.isEmpty && bounds.contains($0) })
            check(state + "_separated", frames.enumerated().allSatisfy { index, frame in
                !frames.dropFirst(index + 1).contains { $0.intersects(frame) }
            })
            check(state + "_buttons_hittable", [primary, pair].allSatisfy {
                guard let button = $0 else { return false }
                let f = button.frame
                return f.width >= 32 && f.height >= 32 && view.hitTest(CGPoint(x: f.midX, y: f.midY)) != nil
            })
            return primary?.frame
        }
        // Events are delivered to our in-process test window only. No system posting.
        func press(_ rect: CGRect?) -> Bool {
            guard let rect = rect else { return false }
            let point = view.convert(CGPoint(x: rect.midX, y: view.isFlipped ? rect.midY : view.bounds.height - rect.midY), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return false }
                window.sendEvent(event)
            }
            return true
        }
        _ = audit("idle", button: "开始通话")
        check("idle_no_capture", !receiver.active && hardware.writes == 0 && capture.starts == 0)
        try hardware.select(hardware.remote)
        inputs.refresh()
        let restore = audit("restore", button: "恢复本机")
        let triggered = press(restore)
        layout()
        check("restore_button_routes_only_mock_input", triggered && inputs.current == .local && hardware.writes == 2)
        let passed = checks.values.allSatisfy { $0 }
        let result: [String: Any] = ["passed": passed, "checks": checks, "physical_devices": false, "captured_audio": false]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/brand-mac.json"), options: .atomic)
        if !passed { exit(1) }
    }
}
#endif
