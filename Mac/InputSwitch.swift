import Foundation
import CoreAudio
import Combine
import CryptoKit

enum InputRole: Equatable { case local, remote, other }

struct InputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let role: InputRole
    var transport: UInt32 = 0
    var restorable: Bool {
        guard !uid.isEmpty, role != .remote, !uid.lowercased().contains("blackhole") else { return false }
        return role == .local || [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
            kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeBuiltIn].contains(transport)
    }
    // Persist only an opaque comparison value. Numeric HAL IDs may change.
    var fingerprint: String {
        Data(SHA256.hash(data: Data((String(transport) + "/" + uid).utf8))).base64EncodedString()
    }

    static func classify(uid: String, transport: UInt32) -> InputRole {
        if uid == "BlackHole2ch_UID" && transport == kAudioDeviceTransportTypeVirtual { return .remote }
        if uid == "BuiltInMicrophoneDevice" && transport == kAudioDeviceTransportTypeBuiltIn { return .local }
        return .other
    }
}

struct InputSnapshot: Equatable {
    var current: AudioDeviceID
    var devices: [InputDevice]
    var selected: InputDevice? { devices.first { $0.id == current } }
    func device(_ role: InputRole) -> InputDevice? { devices.first { $0.role == role } }
}

protocol InputHardware: AnyObject {
    func read() -> InputSnapshot
    func select(_ device: InputDevice) throws
    func transition(from: InputDevice, to: InputDevice) throws
    func observe(_ changed: @escaping () -> Void)
}

extension InputHardware {
    func validateTransition(from expected: InputDevice, to device: InputDevice) throws {
        let value = read()
        guard expected == value.selected, value.devices.contains(device),
              (expected.restorable && device.role == .remote) || (expected.role == .remote && device.restorable) else {
            throw MicError.message("输入设备已变动，已保留你的选择")
        }
    }

    func transition(from: InputDevice, to: InputDevice) throws {
        try validateTransition(from: from, to: to)
        try select(to)
    }
}

/// Only the system default *input* is writable. Every destination is freshly
/// checked by UID, transport and usable input stream, not just a device name.
final class CoreAudioInputs: InputHardware {
    typealias PropertySetter = (AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>, UInt32,
                                UnsafeRawPointer?, UInt32, UnsafeRawPointer) -> OSStatus
    private let setProperty: PropertySetter
    private let system = AudioObjectID(kAudioObjectSystemObject)

    #if DUPLEX_TESTS
    // Even a mistaken call through the default test backend cannot modify HAL.
    init(setProperty: @escaping PropertySetter = { _, _, _, _, _, _ in kAudioHardwareIllegalOperationError }) {
        self.setProperty = setProperty
    }
    #else
    init() { setProperty = AudioObjectSetPropertyData }
    #endif

    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    func read() -> InputSnapshot {
        let current = HALProperty.number(system, kAudioHardwarePropertyDefaultInputDevice)
        let devices = HALProperty.ids(system, kAudioHardwarePropertyDevices).compactMap { id -> InputDevice? in
            var eligible: UInt32 = 0
            guard HALProperty.read(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, &eligible,
                                   scope: kAudioObjectPropertyScopeInput), eligible == 1,
                  !HALProperty.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty,
                  HALProperty.number(id, kAudioDevicePropertyDeviceIsAlive) == 1 else { return nil }
            let uid = HALProperty.string(id, kAudioDevicePropertyDeviceUID)
            let transport = HALProperty.number(id, kAudioDevicePropertyTransportType)
            return InputDevice(id: id, uid: uid, name: HALProperty.string(id, kAudioObjectPropertyName),
                               role: InputDevice.classify(uid: uid, transport: transport), transport: transport)
        }
        return InputSnapshot(current: current, devices: devices)
    }

    func select(_ device: InputDevice) throws {
        guard device.role != .other, read().device(device.role) == device else {
            throw MicError.message("目标输入设备已改变，请重新选择")
        }
        try assign(device)
    }

    func transition(from: InputDevice, to: InputDevice) throws {
        try validateTransition(from: from, to: to)
        // Re-read immediately before the write. Do not overwrite a manual
        // selection that arrived while the available devices were enumerated.
        guard HALProperty.number(system, kAudioHardwarePropertyDefaultInputDevice) == from.id else {
            throw MicError.message("默认输入已改变，自动切换已取消")
        }
        try assign(to)
    }

    private func assign(_ device: InputDevice) throws {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var target = device.id
        let result = setProperty(system, &property, 0, nil, UInt32(MemoryLayout.size(ofValue: target)), &target)
        if result != noErr { throw MicError.message("切换麦克风失败（\(result)）") }
    }

    func observe(_ changed: @escaping () -> Void) {
        removeListeners()
        for key in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
            if AudioObjectAddPropertyListenerBlock(system, &address, .main, block) == noErr {
                listeners.append((address, block))
            }
        }
    }

    private func removeListeners() {
        for (property, block) in listeners {
            var address = property
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, block)
        }
        listeners.removeAll()
    }

    deinit { removeListeners() }
}

enum RemoteInput: Equatable {
    case stopped, waiting, connected, muted, stalled, wrongDevice
    case sending(UUID)

    var label: String {
        switch self {
        case .stopped: return "未启动"
        case .waiting: return "未连接"
        case .connected: return "等声音"
        case .muted: return "已静音"
        case .stalled: return "已中断"
        case .wrongDevice: return "设备不符"
        case .sending: return "传送中"
        }
    }
}

final class InputSwitch: ObservableObject {
    enum Action: Equatable {
        case applied
        case confirm
        case blocked(String)
    }

    @Published private(set) var inputs: InputSnapshot
    @Published private(set) var remote: RemoteInput = .stopped
    @Published private(set) var error: String?
    private let hardware: InputHardware
    private let remoteState: (AudioDeviceID?) -> RemoteInput
    private var acknowledged: UUID?
    private var verification: DispatchWorkItem?
    private var pending: InputDevice?
    var onInputChanged: ((InputSnapshot) -> Void)?
    var onManualSelection: (() -> Void)?

    init(hardware: InputHardware, remoteState: @escaping (AudioDeviceID?) -> RemoteInput) {
        self.hardware = hardware
        self.remoteState = remoteState
        inputs = hardware.read()
        hardware.observe { [weak self] in self?.refresh() }
        tick()
    }

    var current: InputRole { inputs.selected?.role ?? .other }
    var name: String { inputs.selected?.name ?? "未知输入" }
    var title: String {
        let prefix: String
        switch current {
        case .local: prefix = "本机"
        case .remote: prefix = "iPad"
        case .other: prefix = "其他"
        }
        return prefix + " · " + remote.label
    }

    var canSelectRemote: Bool {
        guard case .sending = remote else { return false }
        return inputs.device(.remote) != nil
    }
    var recoveryNeeded: Bool { current == .remote && !canSelectRemote }

    func refresh() {
        let value = hardware.read()
        if value != inputs { inputs = value; onInputChanged?(value) }
        if let pending, pending == inputs.selected {
            self.pending = nil
            verification?.cancel()
            verification = nil
            error = nil
        }
        tick()
    }

    func tick() {
        let value = remoteState(inputs.device(.remote)?.id)
        if value != remote {
            remote = value
            if case .sending(let id) = remote, acknowledged == id { return }
            acknowledged = nil
        }
    }

    func toggle() -> Action {
        refresh()
        switch current {
        case .remote: return select(.local)
        case .local: return select(.remote)
        case .other: return .blocked("当前使用其他输入设备，请明确选择麦克风")
        }
    }

    @discardableResult
    func select(_ target: InputRole, confirmed: Bool = false) -> Action {
        refresh()
        guard target != .other, let device = inputs.device(target) else {
            return .blocked(target == .local ? "找不到 Mac 内置麦克风" : "找不到 BlackHole 2ch")
        }
        if inputs.current == device.id { return .applied }
        if target == .remote {
            guard case let .sending(session) = remote else { return .blocked("请先让 iPad 开始传送，并选择 BlackHole 2ch") }
            guard confirmed || acknowledged == session else { return .confirm }
            acknowledged = session
        }
        do {
            verification?.cancel()
            verification = nil
            pending = nil
            error = nil
            try hardware.select(device)
            onManualSelection?()
            pending = device
            refresh()
            // Core Audio can publish the change asynchronously. Display the
            // observed input and surface an error if the change never takes.
            if pending != nil {
                let check = DispatchWorkItem { [weak self] in self?.verifySelection() }
                verification = check
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: check)
            }
            return .applied
        } catch {
            if target == .remote { acknowledged = nil }
            self.error = error.localizedDescription
            refresh()
            return .blocked(error.localizedDescription)
        }
    }

    func verifySelection() {
        refresh()
        if pending != nil { error = "系统未切换麦克风，请重试"; pending = nil }
    }
}
