import CoreAudio
import Foundation

/// One system mix, including system alerts and processes opened mid-call.
/// The HAL delivers *output* audio. Neither the default input nor a physical
/// microphone is attached to the private aggregate reader.
enum SystemAudio {
    struct Endpoint: Equatable {
        let id: AudioDeviceID
        let uid: String
        let transport: UInt32
        let alive: Bool
        let hasOutput: Bool
        var usable: Bool {
            id != kAudioObjectUnknown && alive && hasOutput &&
                TapTarget.physicalOutput(uid: uid, transport: transport)
        }
    }

    struct Plan: Equatable {
        let main: Endpoint
        let alerts: Endpoint
        let bridge: AudioDeviceID
        let owner: AudioObjectID
        let excluded: [AudioObjectID]

        var valid: Bool {
            main.usable && alerts.usable && bridge != 0 && main.id != bridge && alerts.id != bridge &&
                owner != 0 && excluded.contains(owner) && !excluded.contains(kAudioObjectUnknown) &&
                Set(excluded).count == excluded.count
        }
    }

    private static let hal = AudioObjectID(kAudioObjectSystemObject)
    static let loopUID = "BlackHole2ch_UID"

    static func endpoint(_ id: AudioDeviceID) -> Endpoint {
        Endpoint(id: id, uid: HALProperty.string(id, kAudioDevicePropertyDeviceUID),
                 transport: HALProperty.number(id, kAudioDevicePropertyTransportType),
                 alive: HALProperty.number(id, kAudioDevicePropertyDeviceIsAlive) == 1,
                 hasOutput: !HALProperty.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty)
    }

    static func isBridge(_ id: AudioDeviceID) -> Bool {
        id != kAudioObjectUnknown &&
        HALProperty.number(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual &&
        HALProperty.string(id, kAudioDevicePropertyDeviceUID) == loopUID &&
        HALProperty.number(id, kAudioDevicePropertyDeviceIsAlive) == 1 &&
        !HALProperty.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty &&
        !HALProperty.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty
    }

    @available(macOS 14.2, *)
    static func selfObject() -> AudioObjectID? {
        var pid = getpid()
        var value = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: value))
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(hal, &address, UInt32(MemoryLayout.size(ofValue: pid)), &pid,
                                         &size, &value) == noErr, size == MemoryLayout<AudioObjectID>.size,
              value != kAudioObjectUnknown, HALProperty.number(value, kAudioProcessPropertyPID) == UInt32(bitPattern: pid)
        else { return nil }
        return value
    }

    static func bridgeBundle(_ id: String) -> Bool {
        id == "org.example.remoteaudio.mac" || id == "cc.skylance.remotemicrophone.mac" ||
        id == "com.example.remotemicrophone.mac"
    }

    @available(macOS 14.2, *)
    static func resolve() throws -> Plan {
        let main = endpoint(HALProperty.number(hal, kAudioHardwarePropertyDefaultOutputDevice))
        let alerts = endpoint(HALProperty.number(hal, kAudioHardwarePropertyDefaultSystemOutputDevice))
        guard main.usable && alerts.usable else {
            throw MicError.message("请先确认 Mac 能正常播放声音和提示音，再试一次。")
        }
        let loop = HALProperty.ids(hal, kAudioHardwarePropertyDevices).filter(isBridge)
        guard loop.count == 1, let bridge = loop.first, let owner = selfObject(),
              let processes = HALProperty.knownIDs(hal, kAudioHardwarePropertyProcessObjectList,
                                                  scope: kAudioObjectPropertyScopeGlobal),
              processes.contains(owner),
              HALProperty.number(owner, kAudioProcessPropertyIsRunningOutput) == 1,
              HALProperty.ids(owner, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput).contains(bridge)
        else { throw MicError.message("无法隔离远端麦克风，请结束通话后重试。") }
        // Require the actual writer's PID and object, not just a bundle name.
        // Also exclude coexisting legacy bridges. Never log client identities.
        let excluded = processes.filter { id in
            id == owner || HALProperty.number(id, kAudioProcessPropertyPID) == UInt32(bitPattern: getpid()) ||
                bridgeBundle(HALProperty.string(id, kAudioProcessPropertyBundleID))
        }.sorted()
        let plan = Plan(main: main, alerts: alerts, bridge: bridge, owner: owner, excluded: excluded)
        guard plan.valid else { throw MicError.message("无法确认通话声音的去向。") }
        return plan
    }

    @available(macOS 14.2, *)
    static func description(_ plan: Plan) throws -> CATapDescription {
        guard plan.valid else { throw MicError.message("未能隔离通话声音。") }
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: plan.excluded)
        tap.name = "Remote Audio · 整机通话"
        tap.isPrivate = true
        tap.muteBehavior = .mutedWhenTapped
        if #available(macOS 26.0, *) { tap.isProcessRestoreEnabled = false }
        guard confirms(tap, for: plan) else { throw MicError.message("无法安全接通 Mac 声音。") }
        return tap
    }

    @available(macOS 14.2, *)
    static func confirms(_ tap: CATapDescription, for plan: Plan) -> Bool {
        guard plan.valid, tap.isPrivate, tap.isExclusive, tap.isMixdown, !tap.isMono,
              tap.muteBehavior == .mutedWhenTapped, tap.deviceUID == nil, tap.stream == nil,
              tap.processes.sorted() == plan.excluded.sorted() else { return false }
        if #available(macOS 26.0, *), tap.isProcessRestoreEnabled { return false }
        return true
    }

    // Consolidate readers across processes. Output-only devices and
    // virtual loopback readers (e.g. a screen-sharing tap with no microphone)
    // cannot establish that a real application reads the remote mic.
    static func classify(_ devices: [AudioDeviceID]?, remote: AudioDeviceID,
                         original: AudioDeviceID?) -> AssistantInputRoute {
        guard remote != 0, remote != original, let devices, !devices.contains(0) else { return .unknown }
        if devices.isEmpty { return .idle }
        let set = Set(devices)
        if set == [remote] { return .remote }
        if let original, set == [original] { return .original }
        return .other
    }

    private static func microphones(_ id: AudioDeviceID, remote: AudioDeviceID,
                                    original: AudioDeviceID?, depth: Int = 0) -> [AudioDeviceID]? {
        guard depth < 4, id != 0 else { return nil }
        if id == remote || id == original { return [id] }
        guard let streams = HALProperty.knownIDs(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        else { return nil }
        if streams.isEmpty { return [] }
        let transport = HALProperty.number(id, kAudioDevicePropertyTransportType)
        if transport == kAudioDeviceTransportTypeVirtual { return [] }
        if transport == kAudioDeviceTransportTypeAggregate {
            guard let parts = HALProperty.knownIDs(id, kAudioAggregateDevicePropertyActiveSubDeviceList,
                                                   scope: kAudioObjectPropertyScopeGlobal) else { return nil }
            var inputs: [AudioDeviceID] = []
            for child in parts {
                guard let members = microphones(child, remote: remote, original: original, depth: depth + 1) else { return nil }
                inputs += members
            }
            return inputs
        }
        return [id]
    }

    static func emptyServiceInput(bundle: String, path: String, runningOutput: UInt32) -> Bool {
        guard runningOutput == 0, bundle.hasPrefix("com.apple.") else { return false }
        return (path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/libexec/")) &&
            path.hasSuffix("/corespeechd") && !path.contains("/../")
    }

    @available(macOS 14.2, *)
    static func auxiliaryReader(_ object: AudioObjectID) -> Bool {
        let pid = pid_t(bitPattern: HALProperty.number(object, kAudioProcessPropertyPID))
        var bytes = [CChar](repeating: 0, count: 4096)
        var output: UInt32 = 0
        guard pid > 0, proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0,
              HALProperty.read(object, kAudioProcessPropertyIsRunningOutput, &output) else { return false }
        return emptyServiceInput(bundle: HALProperty.string(object, kAudioProcessPropertyBundleID),
                                 path: String(cString: bytes), runningOutput: output)
    }

    // A process can be reading an audio tap while HAL publishes an empty
    // device list. An empty list alone must never authorize or veto a call.
    // Require independent hardware evidence, including an idle original mic.
    enum InputActivity: Equatable { case idle, running, tapOnly, outputOnly, unknown }

    static func isolated(remote: AudioDeviceID, original: AudioDeviceID?, selected: AudioDeviceID,
                         devices: [AudioDeviceID: InputActivity]) -> Bool {
        guard remote != 0, selected == remote, let original, original != 0, original != remote,
              devices[remote] == .running, devices[original] == .idle, devices[0] == nil else { return false }
        return devices.allSatisfy { id, state in
            id == remote || state == .idle || state == .tapOnly || state == .outputOnly
        }
    }

    @available(macOS 14.2, *)
    private static func activity(_ id: AudioDeviceID) -> InputActivity {
        guard let inputs = HALProperty.knownIDs(id, kAudioDevicePropertyStreams,
                                                scope: kAudioObjectPropertyScopeInput) else { return .unknown }
        if inputs.isEmpty { return .outputOnly }
        var running: UInt32 = 0
        guard HALProperty.read(id, kAudioDevicePropertyDeviceIsRunningSomewhere, &running),
              running <= 1 else { return .unknown }
        if running == 0 { return .idle }
        // The private aggregate used by this bridge contains a tap only.
        // A mixed aggregate, absent device metadata or a virtual microphone
        // running alongside the bridge is never classified as tap-only.
        if HALProperty.number(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAggregate,
           let children = HALProperty.knownIDs(id, kAudioAggregateDevicePropertyActiveSubDeviceList,
                                              scope: kAudioObjectPropertyScopeGlobal), children.isEmpty,
           let taps = HALProperty.knownIDs(id, kAudioAggregateDevicePropertySubTapList,
                                          scope: kAudioObjectPropertyScopeGlobal), !taps.isEmpty { return .tapOnly }
        return .running
    }

    @available(macOS 14.2, *)
    static func hardwareIsolated(remote: AudioDeviceID, original: AudioDeviceID?) -> Bool {
        guard let original, original != remote, isBridge(remote),
              HALProperty.number(original, kAudioDevicePropertyDeviceIsAlive) == 1,
              HALProperty.number(hal, kAudioHardwarePropertyDefaultInputDevice) == remote,
              let ids = HALProperty.knownIDs(hal, kAudioHardwarePropertyDevices,
                                             scope: kAudioObjectPropertyScopeGlobal), !ids.isEmpty,
              ids.count == Set(ids).count else { return false }
        var states = [AudioDeviceID: InputActivity]()
        for id in ids { states[id] = activity(id) }
        let selected = HALProperty.number(hal, kAudioHardwarePropertyDefaultInputDevice)
        return isolated(remote: remote, original: original, selected: selected, devices: states) &&
            ids == HALProperty.knownIDs(hal, kAudioHardwarePropertyDevices, scope: kAudioObjectPropertyScopeGlobal)
    }

    static func validate(_ visible: AssistantInputRoute, emptyReader: Bool,
                         isolated: @autoclosure () -> Bool) -> AssistantInputRoute {
        if emptyReader && (visible == .remote || visible == .idle) && !isolated() { return .unknown }
        // An opaque reader never counts as a verified microphone client.
        return visible
    }

    @available(macOS 14.2, *)
    static func inputRoute(remote: AudioDeviceID, original: AudioDeviceID?) -> AssistantInputRoute {
        guard isBridge(remote), let owner = selfObject(),
              let processes = HALProperty.knownIDs(hal, kAudioHardwarePropertyProcessObjectList,
                                                  scope: kAudioObjectPropertyScopeGlobal) else { return .unknown }
        var devices: [AudioDeviceID] = []
        var emptyReader = false
        for object in processes where object != owner {
            var running: UInt32 = 0
            guard HALProperty.read(object, kAudioProcessPropertyIsRunningInput, &running), running <= 1 else {
                return .unknown
            }
            guard running == 1 else { continue }
            guard let used = HALProperty.knownIDs(object, kAudioProcessPropertyDevices,
                                                  scope: kAudioObjectPropertyScopeInput) else { return .unknown }
            // Never discard an attached physical input. A failed property
            // read above remains fatal and differs from a known empty list.
            if used.isEmpty {
                if !auxiliaryReader(object) { emptyReader = true }
                continue
            }
            for id in used {
                guard let list = microphones(id, remote: remote, original: original) else { return .unknown }
                devices += list
            }
        }
        let result = classify(devices, remote: remote, original: original)
        return validate(result, emptyReader: emptyReader,
                        isolated: hardwareIsolated(remote: remote, original: original))
    }
}
