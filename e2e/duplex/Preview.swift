import SwiftUI
import AppKit

@MainActor
enum PreviewRenderer {
    static func render(_ name: String, receiver: Receiver, menu: InputSwitch, auto: OneTouch) throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        menu.refresh()
        let view = NSHostingView(rootView: ReceiverView(receiver: receiver, inputSwitch: menu, oneTouch: auto))
        let size = view.fittingSize
        let frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.frame = frame
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: frame) else { throw MicError.message("preview unavailable") }
        view.cacheDisplay(in: frame, to: rep)
        let data = rep.representation(using: .png, properties: [:])
        try data?.write(to: URL(fileURLWithPath: "artifacts/duplex-mac-\(name).png"))
    }
}

#if !LIVE_PREVIEW
@main struct MacPreview {
    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let stats = SimCapture.Stats()
        let control = ReturnController { SimCapture(stats) }
        let receiver = Receiver(pairing: LocalFixture.pair, output: OfflineMicSink(), assistant: control,
                                deviceList: { [OfflineMicSink.device] }, makeListener: LocalFixture.listener,
                                allowPeer: LocalFixture.allow, diagnostics: false)
        let hardware = OfflineInputs()
        let menu = InputSwitch(hardware: hardware, remoteState: receiver.inputState)
        let suite = "preview-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let auto = OneTouch(receiver: receiver, inputs: menu, hardware: hardware, protector: OfflineGuard(),
                            defaults: preferences, automatic: false)
        func render(_ name: String) throws {
            try PreviewRenderer.render(name, receiver: receiver, menu: menu, auto: auto)
        }
        try render("idle")
        guard let consent = auto.prepareSystemConsent() else { throw MicError.message("confirmation unavailable") }
        auto.confirmSystem(consent)
        try render("standby")
        receiver.stop()
        auto.listen(false)
        try render("waiting")
        receiver.active = true
        receiver.connected = true
        receiver.status = "传送中"
        try render("active")
        receiver.stop()
        try hardware.select(hardware.remote)
        menu.refresh()
        try render("restore")
    }
}
#endif
