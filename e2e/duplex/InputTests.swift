import AppKit
import CoreAudio

private final class InputFixture: InputHardware {
    static let local = InputDevice(id: 41, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro 麦克风", role: .local)
    static let remote = InputDevice(id: 77, uid: "BlackHole2ch_UID", name: "BlackHole 2ch", role: .remote)
    static let other = InputDevice(id: 81, uid: "external", name: "其他输入", role: .other)
    var value = InputSnapshot(current: 41, devices: [local, remote, other])
    var writes: [AudioDeviceID] = []
    var fail = false
    var ignore = false
    var changed: (() -> Void)?
    func read() -> InputSnapshot { value }
    func select(_ device: InputDevice) throws {
        guard !fail else { throw MicError.message("fixture failed") }
        writes.append(device.id)
        if !ignore { value.current = device.id }
        changed?()
    }
    func observe(_ changed: @escaping () -> Void) { self.changed = changed }
    func external(_ id: AudioDeviceID) { value.current = id; changed?() }
}

extension DuplexTests {
    @MainActor static func inputs() {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let hardware = InputFixture()
        var link: RemoteInput = .stopped
        let model = InputSwitch(hardware: hardware) { _ in link }
        let menu = InputMenuController(model: model, install: false) {}
        check("menu starts read-only", model.current == .local && model.title == "本机 · 未启动" && hardware.writes.isEmpty)
        let idle = menu.makeMenu()
        check("visible remote warning, blocked until data", idle.items.contains { $0.title.contains("请确认 iPad") } &&
              idle.items.first { $0.title.contains("使用 iPad") }?.isEnabled == false)
        for test in [RemoteInput.waiting, .connected, .stalled, .muted, .wrongDevice, .stopped] {
            link = test
            model.tick()
            let result = model.select(.remote, confirmed: true)
            check("remote unavailable \(test.label)", result != .applied && !model.canSelectRemote && hardware.writes.isEmpty)
        }
        let session = UUID()
        link = .sending(session)
        model.tick()
        check("new session needs warning", model.toggle() == .confirm && hardware.writes.isEmpty && model.title == "本机 · 传送中")
        let live = menu.makeMenu()
        if let index = live.items.firstIndex(where: { $0.title.contains("使用 iPad") }) {
            live.performActionForItem(at: index)
        }
        check("real menu action uses requested BlackHole ID on test backend", model.current == .remote &&
              model.title == "iPad · 传送中" && hardware.writes == [77])
        check("one click restores internal mic", model.toggle() == .applied && hardware.writes == [77, 41])
        check("one click to previously confirmed live session", model.toggle() == .applied && hardware.writes == [77, 41, 77])
        link = .waiting
        model.tick()
        check("disconnect explicitly offers restoration, no automatic switch", model.recoveryNeeded && model.title == "iPad · 未连接" &&
              hardware.writes.count == 3)
        let dropped = menu.makeMenu()
        if let index = dropped.items.firstIndex(where: { $0.title == "恢复本机麦克风" }) {
            dropped.performActionForItem(at: index)
        }
        check("menu restores after disconnect", model.current == .local && hardware.writes.last == 41 && !model.recoveryNeeded)
        link = .sending(UUID())
        model.tick()
        check("different connection prompts again", model.toggle() == .confirm && hardware.writes.count == 4)
        hardware.external(81)
        check("external change sync and preserve third device", model.name == "其他输入" && model.current == .other &&
              model.toggle() != .applied && hardware.writes.count == 4)
        hardware.external(41)
        hardware.value.devices.removeAll { $0.role == .remote }
        hardware.changed?()
        check("missing BlackHole cannot switch", !model.canSelectRemote && model.select(.remote, confirmed: true) != .applied)
        hardware.value.devices.append(InputFixture.remote)
        hardware.fail = true
        check("write error preserves visible input", model.select(.remote, confirmed: true) != .applied && model.current == .local && model.error != nil)
        hardware.fail = false
        hardware.ignore = true
        model.select(.remote, confirmed: true)
        model.verifySelection()
        check("unconfirmed writes never reported as selected", model.current == .local && model.error != nil)
        check("no unrelated input targeted", Set(hardware.writes) == [41, 77])
        check("device roles require exact UID and transport", InputDevice.classify(uid: "BlackHole16ch_UID", transport: kAudioDeviceTransportTypeVirtual) == .other &&
              InputDevice.classify(uid: "BlackHole2ch_UID", transport: kAudioDeviceTransportTypeUSB) == .other &&
              InputDevice.classify(uid: "BuiltInSpeakerDevice", transport: kAudioDeviceTransportTypeBuiltIn) == .other)
    }
}
