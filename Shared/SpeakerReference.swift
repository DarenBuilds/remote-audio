import Accelerate
import Foundation

/// A conservative residual-echo stage after the system voice-processing unit.
/// The ONLY reference is the samples actually consumed by the speaker source
/// node. No network packet, microphone or system mix can populate the history.
final class SpeakerReference {
    static let capacity = 24_000     // half a second at 48 kHz
    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: capacity)
    private var tail = 0
    private var used = 0
    private var active = false
    private var updated = -Double.infinity
    private struct Path {
        let delay: Int
        let gain: Float
        let when: Double
    }
    private var path: Path?
    // Up to 20 ms of the previous mic block for a longer fit, never for
    // playback or look-ahead. Released on every stream boundary.
    private var context: (pcm: EncodedPCM, at: Double)?
    private var corrected = 0
    private var epoch: UInt64 = 0

    var correctedBlocks: Int {
        lock.lock()
        defer { lock.unlock() }
        return corrected
    }

    func configure(speaker: Bool) {
        lock.lock()
        defer { lock.unlock() }
        clear()
        active = speaker
        corrected = 0
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        clear()
    }

    private func clear() {
        epoch &+= 1
        path = nil
        context = nil
        tail = 0
        used = 0
        updated = -.infinity
        ring.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: $0.count) }
    }

    // Render thread. Never wait, allocate or perform signal analysis here.
    func record(_ source: UnsafePointer<Float>, frames: Int, now: Double) {
        guard frames > 0, frames <= Self.capacity, lock.try() else { return }
        defer { lock.unlock() }
        guard active else { return }
        if now - updated > 0.25 { tail = 0; used = 0; path = nil; context = nil }
        let count = min(frames, Self.capacity - tail)
        ring.withUnsafeMutableBufferPointer { data in
            data.baseAddress!.advanced(by: tail).update(from: source, count: count)
            if count != frames {
                data.baseAddress!.update(from: source.advanced(by: count), count: frames - count)
            }
        }
        updated = now
        tail = (tail + frames) % Self.capacity
        used = min(Self.capacity, used + frames)
    }

    // Called by the microphone encoder, never by the playback callback.
    func process(_ pcm: EncodedPCM, now: Double) -> EncodedPCM {
        lock.lock()
        guard active, (480...9600).contains(pcm.frames), pcm.data.count == pcm.frames * 2,
              pcm.rms >= 0.0008, used >= pcm.frames, now - updated < 0.25 else {
            context = nil
            lock.unlock()
            return pcm
        }
        let token = epoch
        let previous = context
        context = pcm.frames <= 960 ? (pcm, now) : nil
        let prior = path.flatMap { now - $0.when < 0.5 ? $0 : nil }
        let count = used
        let first = (tail + Self.capacity - count) % Self.capacity
        let n = min(Self.capacity - first, count)
        var reference = [Float](repeating: 0, count: count)
        reference.withUnsafeMutableBufferPointer { output in
            ring.withUnsafeBufferPointer { input in
                output.baseAddress!.update(from: input.baseAddress!.advanced(by: first), count: n)
                if count != n { output.baseAddress!.advanced(by: n).update(from: input.baseAddress!, count: count - n) }
            }
        }
        lock.unlock()
        var learned: Path?
        let input: EncodedPCM
        if pcm.frames <= 960, let previous, previous.pcm.frames == pcm.frames,
           now >= previous.at, now - previous.at <= 0.04, reference.count >= pcm.frames * 2 {
            input = EncodedPCM(data: previous.pcm.data + pcm.data, frames: pcm.frames * 2,
                               rms: max(previous.pcm.rms, pcm.rms))
        } else { input = pcm }
        let result = Self.subtractDominantEcho(input, reference: reference, now: now,
                                               currentFrames: pcm.frames, prior: prior, learned: &learned)
        lock.lock()
        defer { lock.unlock() }
        guard active, token == epoch else { return pcm }
        if let learned { path = learned }
        guard let result, result.rms < pcm.rms * 0.85 else { return pcm }
        corrected += 1
        return result
    }

    // Identify a delay at 12 kHz, refine it at 48 kHz and subtract the
    // least-squares projection only when the far end dominates the block.
    // A second pass handles one strong early reflection. Never gate the mic.
    private static func subtractDominantEcho(_ pcm: EncodedPCM, reference: [Float], now: Double,
                                             currentFrames: Int, prior: Path?, learned: inout Path?) -> EncodedPCM? {
        let factor = 4
        let count = pcm.frames
        var samples = [Float](repeating: 0, count: count)
        pcm.data.withUnsafeBytes { source in
            for i in 0..<count {
                samples[i] = Float(source.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self).littleEndian) / 32768
            }
        }
        func reduce(_ signal: [Float]) -> [Float] {
            var output = [Float](repeating: 0, count: signal.count / factor)
            // Box filter for delay search only. Full-rate correlation and
            // subtraction below reject low-frequency look-alikes.
            signal.withUnsafeBufferPointer { source in
                output.withUnsafeMutableBufferPointer { dest in
                    let taps = [Float](repeating: 1 / Float(factor), count: factor)
                    vDSP_desamp(source.baseAddress!, vDSP_Stride(factor), taps, dest.baseAddress!,
                                vDSP_Length(dest.count), vDSP_Length(factor))
                }
            }
            return output
        }
        let coarse = reduce(reference)
        var applied = false
        for pass in 0..<2 {
            let micPower = vDSP.sumOfSquares(samples)
            guard micPower >= Float(count) * 0.0008 * 0.0008 else { break }
            let needle = reduce(samples)
            let m = needle.count
            let candidates = coarse.count - m + 1
            guard candidates > 0, m >= 40 else { break }
            var dots = [Float](repeating: 0, count: candidates)
            vDSP_conv(coarse, 1, needle, 1, &dots, 1, vDSP_Length(candidates), vDSP_Length(m))
            let minimum = Float(m) * 0.001 * 0.001
            var energy = vDSP.sumOfSquares(coarse.prefix(m))
            var best: Float = 0
            var offset = 0
            for i in 0..<candidates {
                if i != 0 {
                    let old = coarse[i - 1], next = coarse[i + m - 1]
                    energy += next * next - old * old
                }
                guard energy > minimum else { continue }
                let score = dots[i] * dots[i] / energy
                if score > best { best = score; offset = i * factor }
            }
            guard best > 0.40 * vDSP.sumOfSquares(needle) || (pass == 0 && prior != nil) else { break }
            var exact: Float = 0
            var gain: Float = 0
            var delay = 0
            reference.withUnsafeBufferPointer { far in
                samples.withUnsafeBufferPointer { near in
                    func refine(around center: Int, radius: Int) {
                        let start = max(0, center - radius)
                        let end = min(reference.count - count, center + radius)
                        guard start <= end else { return }
                        for i in start...end {
                            var dot: Float = 0, power: Float = 0
                            let ptr = far.baseAddress!.advanced(by: i)
                            vDSP_dotpr(ptr, 1, near.baseAddress!, 1, &dot, vDSP_Length(count))
                            vDSP_svesq(ptr, 1, &power, vDSP_Length(count))
                            guard power > Float(count) * 0.001 * 0.001 else { continue }
                            let score = dot * dot / (power * micPower)
                            if score > exact { exact = score; gain = dot / power; delay = i }
                        }
                    }
                    refine(around: offset, radius: factor)
                    if pass == 0, let prior {
                        refine(around: reference.count - count - prior.delay, radius: 12)
                    }
                }
            }
            let lag = reference.count - count - delay
            let stable = pass == 0 && prior.map {
                abs(lag - $0.delay) <= 24 && abs(gain - $0.gain) <= abs($0.gain) * 0.30
            } == true
            // A periodically voiced syllable elsewhere in the ring can match
            // by accident. Relax the high threshold only for a stable path.
            guard abs(gain) >= 0.006, abs(gain) <= 1.5 else { break }
            // Learn a likely path before modifying audio. Require two aligned
            // observations for all but a nearly exact copy of the far signal.
            if pass == 0 && exact > 0.87 { learned = Path(delay: lag, gain: gain, when: now) }
            let minimumCorrelation: Float = stable ? 0.82 : (count < 1440 ? 0.997 : 0.98)
            guard exact >= minimumCorrelation * minimumCorrelation else { break }
            for i in 0..<count { samples[i] -= gain * reference[i + delay] }
            applied = true
        }
        guard applied else { return nil }
        let current = Array(samples.suffix(currentFrames))
        let data = current.map { Int16((max(-1, min(1, $0)) * 32767).rounded()).littleEndian }
            .withUnsafeBytes { Data($0) }
        return EncodedPCM(data: data, frames: currentFrames, rms: sqrt(vDSP.sumOfSquares(current) / Float(currentFrames)))
    }
}
