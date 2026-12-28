import Foundation
import CoreAudio

// Optional acceptance probe. This executable never opens a device, starts
// I/O, creates a tap or changes a property. Output is limited to categories,
// counts and comparisons with the baseline. No device UIDs, PIDs or app names.
@main struct ObserveSystemRoute {
    private static let hal = AudioObjectID(kAudioObjectSystemObject)
    private static func current(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        HALProperty.number(hal, selector)
    }
    private static func category(_ id: AudioDeviceID, _ bridge: AudioDeviceID) -> String {
        if id == 0 { return "unknown" }
        if id == bridge { return "remote" }
        switch HALProperty.number(id, kAudioDevicePropertyTransportType) {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case 0: return "unknown"
        default: return "external"
        }
    }

    private static func snapshot(input: AudioDeviceID, main: AudioDeviceID,
                                 alerts: AudioDeviceID, remote: AudioDeviceID) throws -> Data {
        guard #available(macOS 14.2, *) else { throw MicError.message("Unsupported OS") }
        let mic = current(kAudioHardwarePropertyDefaultInputDevice)
        let output = current(kAudioHardwarePropertyDefaultOutputDevice)
        let system = current(kAudioHardwarePropertyDefaultSystemOutputDevice)
        let original = input != remote ? input : HALProperty.ids(hal, kAudioHardwarePropertyDevices).first {
            HALProperty.string($0, kAudioDevicePropertyDeviceUID) == "BuiltInMicrophoneDevice"
        }
        let isolated = SystemAudio.hardwareIsolated(remote: remote, original: original)
        let clients = HALProperty.knownIDs(hal,kAudioHardwarePropertyProcessObjectList,scope:kAudioObjectPropertyScopeGlobal)
        var counts: [String: Int] = [:]
        func note(_ field: String) { counts[field, default: 0] += 1 }
        for client in clients ?? [] {
            var runIn: UInt32 = 0, runOut: UInt32 = 0
            guard HALProperty.read(client,kAudioProcessPropertyIsRunningInput,&runIn),
                  HALProperty.read(client,kAudioProcessPropertyIsRunningOutput,&runOut) else {
                note("unreadable")
                continue
            }
            guard runIn == 1 || runOut == 1 else { continue }
            let app = HALProperty.string(client,kAudioProcessPropertyBundleID)
            let writer = SystemAudio.bridgeBundle(app)
            let role = app.hasPrefix("com.openai.") ? "assistant" : (app.hasPrefix("com.apple.") ? "os" : "other")
            if runIn == 1 && !writer {
                if let using = HALProperty.knownIDs(client,kAudioProcessPropertyDevices,scope:kAudioObjectPropertyScopeInput) {
                    if using.isEmpty && !SystemAudio.auxiliaryReader(client) {
                        note(isolated ? "empty_list_checked" : "unresolved_input")
                    }
                    let inputs = Set(using)
                    if inputs.contains(remote) { note("remote_reader"); note("remote_"+role) }
                    if let original, inputs.contains(original) { note("original_reader"); note("original_"+role) }
                    for item in inputs where item != remote && item != original {
                        let channels = HALProperty.ids(item,kAudioDevicePropertyStreams,scope:kAudioObjectPropertyScopeInput)
                        if !channels.isEmpty { note("extra_input_"+category(item,remote)) }
                    }
                } else { note("unresolved_input") }
            }
            if runOut == 1 {
                let outs = HALProperty.ids(client,kAudioProcessPropertyDevices,scope:kAudioObjectPropertyScopeOutput)
                if writer {
                    if outs.contains(remote) { note("writer_to_remote") }
                    if outs.contains(output) || outs.contains(system) { note("writer_to_local") }
                } else {
                    if outs.contains(output) || outs.contains(system) { note("player_"+role) }
                    if outs.contains(remote) { note("shared_device_"+role) }
                }
            }
        }
        let result: [String: Any] = [
            "input": category(mic,remote), "output": category(output,remote),
            "alerts": category(system,remote), "same_input": input != 0 && input == mic,
            "same_output": main != 0 && main == output, "same_alerts": alerts != 0 && alerts == system,
            "known_clients": clients != nil, "hardware_isolated": isolated, "counters": counts
        ]
        return try JSONSerialization.data(withJSONObject: result,options:[.sortedKeys])
    }

    static func main() throws {
        let devices = HALProperty.ids(hal,kAudioHardwarePropertyDevices).filter(SystemAudio.isBridge)
        guard devices.count == 1, let bridge = devices.first else { throw MicError.message("Bridge unavailable") }
        let input = current(kAudioHardwarePropertyDefaultInputDevice)
        let output = current(kAudioHardwarePropertyDefaultOutputDevice)
        let alerts = current(kAudioHardwarePropertyDefaultSystemOutputDevice)
        while let line = readLine(), line == "state" {
            let bytes = try snapshot(input:input, main:output, alerts:alerts, remote:bridge)
            print(String(decoding:bytes,as:UTF8.self))
            fflush(stdout)
        }
    }
}
