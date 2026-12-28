import AVFoundation
import AudioToolbox

// The second protected path is used only after the normal AVAudioEngine
// graph repeatedly fails on the same approved route. No aggregate, route
// override, microphone monitor or system mix is created here.
final class CallVoiceUnit {
    // A single full-duplex unit uses bus 1 for mic input, bus 0 for output.
    // The app's client formats match each other even on a different hardware
    // clock. Unavailable conversion fails the build, never the echo guard.
    static let frames: AVAudioFrameCount = 4096
    private var unit: AudioUnit?
    private let output: HeadphoneBuffer
    private let input: (AVAudioPCMBuffer) -> Void
    private let work = DispatchQueue(label: "duplex.voiceio.mic", qos: .userInitiated)
    private let lock = NSLock()
    private var pool: [AVAudioPCMBuffer]
    private var live = true
    private var initialized = false
    private var started = false

    init(output: HeadphoneBuffer, input: @escaping (AVAudioPCMBuffer) -> Void) throws {
        self.output = output
        self.input = input
        pool = (0..<4).compactMap { _ in AVAudioPCMBuffer(pcmFormat: HeadphoneBuffer.format,
                                                         frameCapacity: Self.frames) }
        guard pool.count == 4 else { throw MicError.message("通话缓冲区不可用") }
    }

    private func integer(_ property: AudioUnitPropertyID, bus: UInt32) -> UInt32? {
        guard let unit else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioUnitGetProperty(unit, property, kAudioUnitScope_Global, bus, &value, &size) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }

    var running: Bool { started && integer(kAudioOutputUnitProperty_IsRunning, bus: 0) == 1 }
    var processing: Bool {
        // Voice I/O exposes the bypass flag on the input element. Some
        // versions expose the global property on element 0.
        (integer(kAUVoiceIOProperty_BypassVoiceProcessing, bus: 1) ??
            integer(kAUVoiceIOProperty_BypassVoiceProcessing, bus: 0)) == 0
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    func start() throws {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw MicError.message("语音处理不可用") }
        try check(AudioComponentInstanceNew(component, &unit))
        guard let unit else { throw MicError.message("语音处理未启动") }
        func set<T>(_ key: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: UInt32, _ value: T) throws {
            var value = value
            try withUnsafePointer(to: &value) { ptr in
                try check(AudioUnitSetProperty(unit, key, scope, bus, ptr, UInt32(MemoryLayout<T>.size)))
            }
        }
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1))
        let format = HeadphoneBuffer.format.streamDescription.pointee
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format)
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format)
        // Bypass defaults to zero, but always verify it before opening the gate.
        guard processing else { throw MicError.message("外放回声消除未开启") }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let capture = AURenderCallbackStruct(inputProc: { context, flags, stamp, _, frames, _ in
            Unmanaged<CallVoiceUnit>.fromOpaque(context).takeUnretainedValue()
                .pull(flags, stamp: stamp, frames: frames)
        }, inputProcRefCon: context)
        let render = AURenderCallbackStruct(inputProc: { context, flags, _, _, frames, buffers in
            guard let buffers else { return noErr }
            let source = Unmanaged<CallVoiceUnit>.fromOpaque(context).takeUnretainedValue()
            if source.render(buffers, frames: frames, now: ProcessInfo.processInfo.systemUptime) == 0 {
                flags.pointee.insert(.unitRenderAction_OutputIsSilence)
            }
            return noErr
        }, inputProcRefCon: context)
        try set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, capture)
        try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, render)
        try check(AudioUnitInitialize(unit))
        initialized = true
        try check(AudioOutputUnitStart(unit))
        started = true
        guard processing else { throw MicError.message("外放回声消除未开启") }
    }

    @discardableResult
    func render(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: UInt32, now: Double) -> Int {
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        guard list.count == 1, frames > 0, frames <= Self.frames, list[0].mNumberChannels == 1,
              Int(list[0].mDataByteSize) >= Int(frames) * MemoryLayout<Float>.size,
              let data = list[0].mData?.assumingMemoryBound(to: Float.self) else {
            for buffer in list {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return 0
        }
        return output.render(data, frames: Int(frames), now: now)
    }

    // Never encode AAC, run the residual filter or wait on a producer on
    // the audio unit's render thread. Drop overload instead of a backlog.
    private func pull(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                      stamp: UnsafePointer<AudioTimeStamp>, frames: UInt32) -> OSStatus {
        guard let unit, frames > 0, frames <= Self.frames, lock.try() else { return noErr }
        guard live, let buffer = pool.popLast() else { lock.unlock(); return noErr }
        lock.unlock()
        buffer.frameLength = frames
        let result = AudioUnitRender(unit, flags, stamp, 1, frames, buffer.mutableAudioBufferList)
        let arrival = ProcessInfo.processInfo.systemUptime
        work.async { [self] in
            lock.lock()
            let deliver = live && result == noErr && ProcessInfo.processInfo.systemUptime - arrival < 0.10
            lock.unlock()
            if deliver { input(buffer) }
            lock.lock()
            pool.append(buffer)
            lock.unlock()
        }
        return result
    }

    func stop() {
        lock.lock()
        live = false
        lock.unlock()
        guard let unit else { return }
        if started { AudioOutputUnitStop(unit) }
        if initialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
        started = false
        initialized = false
        self.unit = nil
    }

    deinit { stop() }
}
