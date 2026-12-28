import AppKit
import CoreAudio

// Legacy application scopes never widen into system audio. The new scope
// uses a separate, versioned grant and a different Core Audio tap.
enum AssistantApp: String, CaseIterable, Identifiable {
    case wholeMac = "voicebridge.system-output.v1"
    case chatGPT = "ChatGPT / Codex"
    case skydive = "Skydive"
    case classic = "ChatGPT Classic"
    case openSkydive = "OpenSkydive"
    var id: Self { self }

    func allows(bundle: String, owner: String, pid: pid_t) -> Bool {
        guard pid > 0, pid != getpid(), !bundle.isEmpty, !owner.isEmpty else { return false }
        switch self {
        case .wholeMac: return false
        case .chatGPT:
            return owner == "com.openai.codex" &&
                ["com.openai.codex", "com.openai.codex.helper", "com.openai.codex.helper.renderer"].contains(bundle)
        case .skydive:
            return ["com.openai.codex", "com.openai.sky.dive"].contains(owner) &&
                ["com.openai.sky.dive", "com.openai.sky.dive.agent"].contains(bundle)
        case .classic:
            return owner == "com.openai.chat" && bundle == owner
        case .openSkydive:
            return owner == "ai.openskydive.app" && bundle == owner
        }
    }
}

// The selected default is not proof of what a running client reads. The
// Process class exposes active IO and separate input/output device lists.
// A single additional microphone disqualifies the complete assistant.
enum AssistantInputRoute: String, Equatable {
    case idle, remote, original, other, unknown

    struct Reader {
        let running: UInt32?
        let devices: [AudioDeviceID]?
    }
    static func assess(_ readers: [Reader], remote: AudioDeviceID, original: AudioDeviceID?) -> Self {
        guard remote != kAudioObjectUnknown, remote != original else { return .unknown }
        var inputs = Set<AudioDeviceID>()
        var uncertain = false
        for item in readers {
            if item.running == 0 { continue }
            guard item.running == 1, let devices = item.devices,
                  !devices.isEmpty, !devices.contains(kAudioObjectUnknown) else {
                uncertain = true
                continue
            }
            inputs.formUnion(devices)
        }
        if inputs.count > 1 { return .other }
        if uncertain { return .unknown }
        guard let only = inputs.first else { return .idle }
        if only == remote { return .remote }
        if only == original { return .original }
        return .other
    }

    static func inspect(_ app: AssistantApp, remote: AudioDeviceID, original: AudioDeviceID?) -> Self {
        guard #available(macOS 14.2, *) else { return .unknown }
        if app == .wholeMac { return SystemAudio.inputRoute(remote: remote, original: original) }
        guard let processes = TapTarget.authorized(app) else { return .unknown }
        return assess(processes.map { id in
            var active: UInt32 = 0
            let known = HALProperty.read(id, kAudioProcessPropertyIsRunningInput, &active)
            let devices = known && active == 1
                ? HALProperty.knownIDs(id, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) : nil
            return Reader(running: known ? active : nil, devices: devices)
        }, remote: remote, original: original)
    }
}

struct TapTarget: Equatable {
    let output: AudioDeviceID
    let uid: String
    // Included process IDs for a legacy source. Exclusively the verified
    // bridge process IDs to omit for an approved system call.
    let objects: [AudioObjectID]
    var system: SystemAudio.Plan? = nil

    static func physicalOutput(uid: String, transport: UInt32) -> Bool {
        let hardware = [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
                        kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeBluetooth,
                        kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeHDMI,
                        kAudioDeviceTransportTypeDisplayPort]
        return !uid.isEmpty && !uid.lowercased().contains("blackhole") && hardware.contains(transport)
    }

    // A duplex HAL client can list its bidirectional input device alongside
    // the physical playback endpoint. That listing never grants access to the
    // virtual stream. Only the existing physical UID/stream is tapped.
    struct BridgeInput {
        let selected: AudioDeviceID
        let uid: String
        let transport: UInt32
        let running: UInt32?
        let inputs: [AudioDeviceID]?

        func provesReader(of id: AudioDeviceID) -> Bool {
            selected == id && id != kAudioObjectUnknown && uid == "BlackHole2ch_UID" &&
            transport == kAudioDeviceTransportTypeVirtual && running == 1 && inputs == [id]
        }
    }

    enum OutputBinding: String {
        case primary, systemMix, idle, primaryWithBridgeInput, unreadable, noPrimary, extraOutput, inputMismatch
        var permitted: Bool { self == .primary || self == .idle || self == .primaryWithBridgeInput }
    }

    static func binding(devices: [AudioDeviceID]?, running: UInt32?, output: AudioDeviceID,
                        bridge: BridgeInput? = nil) -> OutputBinding {
        guard let devices, output != kAudioObjectUnknown, !devices.contains(kAudioObjectUnknown),
              running == 0 || running == 1 else { return .unreadable }
        if devices.isEmpty { return running == 0 ? .idle : .noPrimary }
        guard devices.contains(output) else { return .noPrimary }
        let other = devices.filter { $0 != output }
        if other.isEmpty { return .primary }
        guard devices.count == 2, other.count == 1, let bridge, bridge.selected == other[0] else { return .extraOutput }
        guard bridge.provesReader(of: other[0]) else { return .inputMismatch }
        return .primaryWithBridgeInput
    }

    static func matchesOutput(devices: [AudioDeviceID]?, running: UInt32?, output: AudioDeviceID) -> Bool {
        binding(devices: devices, running: running, output: output).permitted
    }

    @available(macOS 14.2, *)
    private static func currentReader(_ process: AudioObjectID) -> BridgeInput {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let selected = HALProperty.number(system, kAudioHardwarePropertyDefaultInputDevice)
        var inputActive: UInt32 = 0
        let known = HALProperty.read(process, kAudioProcessPropertyIsRunningInput, &inputActive)
        return BridgeInput(selected: selected, uid: HALProperty.string(selected, kAudioDevicePropertyDeviceUID),
                           transport: HALProperty.number(selected, kAudioDevicePropertyTransportType),
                           running: known ? inputActive : nil, inputs: HALProperty.knownIDs(
                              process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))
    }

    // HAL's process list may include an Electron helper without a corresponding
    // NSRunningApplication. Resolve the outer application bundle by executable
    // path as well as requiring an exact audio process identifier.
    private static func owner(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let executable = String(cString: path)
        guard let end = executable.range(of: ".app/Contents/") else { return nil }
        let root = String(executable[..<end.lowerBound]) + ".app"
        return Bundle(url: URL(fileURLWithPath: root))?.bundleIdentifier
    }

    @available(macOS 14.2, *)
    static func authorized(_ app: AssistantApp) -> [AudioObjectID]? {
        HALProperty.knownIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList,
                             scope: kAudioObjectPropertyScopeGlobal)?.filter { object in
            let bundle = HALProperty.string(object, kAudioProcessPropertyBundleID)
            guard bundle.hasPrefix("com.openai.") || bundle == "ai.openskydive.app" else { return false }
            let pid = pid_t(bitPattern: HALProperty.number(object, kAudioProcessPropertyPID))
            guard let owner = owner(of: pid) else { return false }
            return app.allows(bundle: bundle, owner: owner, pid: pid)
        }.sorted()
    }

    @available(macOS 14.2, *)
    static func resolve(_ app: AssistantApp, automatic: Bool = false,
                        observe: (OutputBinding) -> Void = { _ in }) throws -> TapTarget? {
        if app == .wholeMac {
            guard automatic else { throw MicError.message("请先在 Mac 允许整机通话") }
            let plan = try SystemAudio.resolve()
            observe(.systemMix)
            return TapTarget(output: plan.main.id, uid: plan.main.uid, objects: plan.excluded, system: plan)
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let output = HALProperty.number(system, kAudioHardwarePropertyDefaultOutputDevice)
        let uid = HALProperty.string(output, kAudioDevicePropertyDeviceUID)
        let transport = HALProperty.number(output, kAudioDevicePropertyTransportType)
        guard output != kAudioObjectUnknown, physicalOutput(uid: uid, transport: transport),
              !HALProperty.ids(output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty else {
            throw MicError.message("请把助手声音送到 Mac 内置扬声器或真实耳机")
        }
        guard let candidates = authorized(app) else { throw MicError.message("暂时无法确认助手播放设备") }
        var ids: [AudioObjectID] = []
        var route: OutputBinding = .idle
        for object in candidates {
            let devices = HALProperty.knownIDs(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            var running: UInt32 = 0
            let known = HALProperty.read(object, kAudioProcessPropertyIsRunningOutput, &running)
            let reader = automatic && devices?.count == 2 ? currentReader(object) : nil
            let disposition = binding(devices: devices, running: known ? running : nil, output: output, bridge: reader)
            if disposition.permitted {
                if route == .idle || disposition == .primaryWithBridgeInput { route = disposition }
                ids.append(object)
            } else if !known || running != 0 || disposition == .unreadable {
                observe(disposition)
                throw MicError.message("助手另有播放设备，未接管")
            }
        }
        guard !ids.isEmpty else { return nil }
        observe(route)
        return TapTarget(output: output, uid: uid, objects: ids)
    }
}

enum HALProperty {
    static func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ value: inout T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        guard id != kAudioObjectUnknown else { return false }
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var bytes = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, $0) == noErr && bytes == MemoryLayout<T>.size
        }
    }

    static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var value: UInt32 = 0
        return read(id, selector, &value) ? value : 0
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var value: Unmanaged<CFString>?
        guard read(id, selector, &value), let value else { return "" }
        return value.takeRetainedValue() as String
    }

    static func ids(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        knownIDs(id, selector, scope: scope) ?? []
    }

    static func knownIDs(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size <= 65536, size.isMultiple(of: 4) else { return nil }
        if size == 0 { return [] }
        var values = [UInt32](repeating: 0, count: Int(size / 4))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &values) == noErr,
              size.isMultiple(of: 4), size / 4 <= values.count else { return nil }
        let valid = Array(values.prefix(Int(size / 4)))
        return valid.contains(kAudioObjectUnknown) ? nil : valid
    }
}
