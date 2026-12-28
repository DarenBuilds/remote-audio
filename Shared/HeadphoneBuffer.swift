import AVFoundation

// Only the decoded return stream can use this trim. The shipping microphone,
// system volume, speaker AEC reference and OS hearing protection are independent.
enum ReplyGain: Int, CaseIterable {
    case original = 0, clear = 6, stronger = 12
    var label: String {
        switch self {
        case .original: return "原声"
        case .clear: return "+6 dB"
        case .stronger: return "+12 dB"
        }
    }
    var multiplier: Float { powf(10, Float(rawValue) / 20) }
}

// One producer (the serialized AAC decoder). Never run the gain controller
// or inspect the route on a hardware render callback. Do not store PCM here.
private struct ReplyTrim {
    var level: ReplyGain = .original
    var gain: Float = 1
    var reducedBlocks = 0
    var decodedRMS: Float = 0
    var playbackRMS: Float = 0
    var peak: Float = 0

    mutating func reset() {
        gain = 1
        decodedRMS = 0
        playbackRMS = 0
    }

    mutating func convert(_ pcm: Data) -> [Float] {
        let count = pcm.count / 2
        var rawEnergy: Float = 0, loudest: Float = 0, energy: Float = 0
        var samples = [Float](repeating: 0, count: count)
        pcm.withUnsafeBytes { bytes in
            for i in samples.indices {
                let raw = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self).littleEndian) / 32768
                rawEnergy += raw * raw
                samples[i] = raw * 0.85
                loudest = max(loudest, abs(samples[i]))
            }
        }
        let normal = level == .original
        let requested = level.multiplier
        // Inspect the complete decoded AAC packet before boosting it. Attack
        // immediately on peaks, raise gain slowly over at least 200 ms.
        let ceiling = max(1, 0.56 / max(loudest, 0.00001))
        let target = min(requested, ceiling)
        gain = min(gain, target)
        if target < requested { reducedBlocks += 1 }
        let step = (requested - 1) / 9600
        for i in samples.indices {
            gain = min(target, gain + step)
            let amplified = samples[i] * gain
            let magnitude = abs(amplified)
            var value = amplified
            if normal {
                value = min(HeadphoneBuffer.peak, max(-HeadphoneBuffer.peak, amplified))
            } else if magnitude > 0.56 {
                // Smooth knee, asymptotic to the existing 0.72 speaker ceiling.
                let extra = magnitude - 0.56
                let limited = 0.56 + extra / (1 + extra / (HeadphoneBuffer.peak - 0.56))
                value = amplified < 0 ? -limited : limited
            }
            samples[i] = value
            energy += value * value
            peak = max(peak, abs(value))
        }
        decodedRMS = sqrt(rawEnergy / Float(count))
        playbackRMS = sqrt(energy / Float(count))
        return samples
    }
}

// A source node joins the same voice-processing engine as the microphone.
// The render callback never waits for a producer and never schedules a backlog.
final class HeadphoneBuffer {
    static let capacity = 7 * 1024      // 149 ms at 48 kHz
    static let peak: Float = 0.72
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    private let lock = NSLock()
    private var samples = [Float](repeating: 0, count: capacity)
    private var read = 0
    private var queued = 0
    private var primed = false
    private var lastWrite = -Double.infinity
    private var overflows = 0
    // Count even an empty render. A live mic alone cannot prove the player
    // survived a session reconfiguration. Never use queued frames as proof.
    private var pulls: UInt64 = 0
    var renderCycles: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return pulls
    }
    private var rendered = 0
    private var underruns = 0
    private var audibleRenders = 0
    let reference = SpeakerReference()
    private var trim = ReplyTrim()
    // The decoder, call supervisor and diagnostics are serialized on main.
    var gain: ReplyGain { trim.level }
    func setGain(_ value: ReplyGain, headphones: Bool) {
        let next = headphones ? value : .original
        guard next != trim.level else { return }
        if next.rawValue < trim.level.rawValue { flush() }
        trim.level = next
    }
    var levelInfo: [String: Any] {
        ["gain_db": trim.level.rawValue, "limited_blocks": trim.reducedBlocks,
         "decoded_rms": trim.decodedRMS, "playback_rms": trim.playbackRMS, "peak": trim.peak]
    }

    func prepareForCall(speaker: Bool) {
        trim = ReplyTrim()
        lock.lock()
        defer { lock.unlock() }
        clear()
        rendered = 0
        overflows = 0
        underruns = 0
        audibleRenders = 0
        lastWrite = -.infinity
        reference.configure(speaker: speaker)
    }

    var snapshot: (queued: Int, overflows: Int, rendered: Int, underruns: Int, audibleRenders: Int) {
        lock.lock(); defer { lock.unlock() }
        return (queued, overflows, rendered, underruns, audibleRenders)
    }

    @discardableResult
    func enqueue(_ pcm: Data, now: Double) -> Float {
        guard !pcm.isEmpty, pcm.count <= 2048, pcm.count.isMultiple(of: 2) else { return 0 }
        let count = pcm.count / 2
        let converted = trim.convert(pcm)
        lock.lock(); defer { lock.unlock() }
        if now - lastWrite > 0.25 {
            if queued > 0 { overflows += 1 }
            clear()
        } else if queued + count > samples.count {
            let excess = queued + count - samples.count
            read = (read + excess) % samples.count
            queued -= excess
            overflows += 1
        }
        lastWrite = now
        let tail = (read + queued) % samples.count
        let end = min(samples.count - tail, count)
        samples.withUnsafeMutableBufferPointer { ring in
            converted.withUnsafeBufferPointer { source in
                ring.baseAddress!.advanced(by: tail).update(from: source.baseAddress!, count: end)
                if end < count {
                    ring.baseAddress!.update(from: source.baseAddress!.advanced(by: end), count: count - end)
                }
            }
        }
        queued += count
        return trim.playbackRMS
    }

    func render(_ destination: UnsafeMutablePointer<Float>, frames: Int, now: Double) -> Int {
        destination.update(repeating: 0, count: frames)
        guard lock.try() else { return 0 }
        defer { lock.unlock() }
        if frames > 0 { pulls &+= 1 }
        if now - lastWrite > 0.25 { clear(); return 0 }
        guard queued > 0 else {
            if primed { underruns += 1 }
            primed = false
            return 0
        }
        // Two extra AAC packets absorb modest cell-network jitter. Don't strand
        // the last packet of a short utterance when the source becomes silent.
        if !primed && (queued >= 3072 || now - lastWrite > 0.065) { primed = true }
        guard primed else { return 0 }
        let count = min(queued, frames)
        var audible = false
        for i in 0..<count {
            destination[i] = samples[read]
            if abs(destination[i]) > 0.001 { audible = true }
            read = (read + 1) % samples.count
        }
        queued -= count
        rendered += count
        if audible { audibleRenders += 1 }
        if count < frames { primed = false; underruns += 1 }
        if count > 0 { reference.record(destination, frames: frames, now: now) }
        return count
    }

    func node() -> AVAudioSourceNode {
        AVAudioSourceNode(format: Self.format) { [self] silence, _, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            guard list.count == 1, list[0].mNumberChannels == 1,
                  Int(list[0].mDataByteSize) >= Int(frames) * MemoryLayout<Float>.size,
                  let ptr = list[0].mData?.assumingMemoryBound(to: Float.self) else {
                for buffer in list { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
                silence.pointee = true
                return noErr
            }
            let count = render(ptr, frames: Int(frames), now: ProcessInfo.processInfo.systemUptime)
            silence.pointee = ObjCBool(count == 0)
            return noErr
        }
    }

    func flush() {
        trim.reset()
        lock.lock(); defer { lock.unlock() }
        clear()
        samples.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: $0.count) }
        reference.reset()
        lastWrite = -.infinity
    }

    private func clear() { read = 0; queued = 0; primed = false }
}
