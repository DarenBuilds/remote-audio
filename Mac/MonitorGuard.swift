import Accelerate
import Foundation

/// Last line of defense if another audio client monitors the
/// microphone. Compare 64 ms of its output with at most 750 ms of recent
/// BlackHole input. The 2 kHz mono traces are transient, session-local, and
/// never transmitted or persisted. This is not an acoustic echo canceller.
struct MonitorGuard {
    struct Trace {
        private var total: Float = 0
        private var count = 0

        mutating func reduce(_ pcm: Data) -> [Float] {
            var values: [Float] = []
            values.reserveCapacity(pcm.count / 48 + 1)
            pcm.withUnsafeBytes { bytes in
                for index in 0..<(pcm.count / 2) {
                    total += Float(bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self).littleEndian)
                    count += 1
                    if count == 24 {
                        values.append(total / (24 * 32768))
                        count = 0
                        total = 0
                    }
                }
            }
            return values
        }
    }

    enum Decision { case allow, hold, stop }
    private let window = 128
    private let capacity = 1500
    private var recorder = Trace()
    private var microphone: [Float] = []
    private var playback: [Float] = []
    private var latest = -Double.infinity
    private var lastOutput = -Double.infinity
    private var matched = false

    mutating func noteMicrophone(_ pcm: Data, at stamp: Double) {
        if stamp - latest > 0.3 { self = MonitorGuard() }
        latest = stamp
        microphone.append(contentsOf: recorder.reduce(pcm))
        if microphone.count > capacity { microphone.removeFirst(microphone.count - capacity) }
    }

    mutating func check(_ samples: [Float], at stamp: Double) -> Decision {
        if stamp - lastOutput > 0.15 {
            playback.removeAll(keepingCapacity: true)
            matched = false
        }
        lastOutput = stamp
        if stamp - latest > 0.75 {
            self = MonitorGuard()
            return .allow
        }
        playback.append(contentsOf: samples)
        if playback.count > window { playback.removeFirst(playback.count - window) }
        guard playback.count == window, microphone.count >= window, isDuplicate else {
            matched = false
            return .allow
        }
        if matched { return .stop }
        matched = true
        return .hold
    }

    private var isDuplicate: Bool {
        let energy = vDSP.sumOfSquares(playback)
        let threshold = Float(window) * 0.002 * 0.002
        guard energy >= threshold else { return false }
        let n = microphone.count - window + 1
        var dots = [Float](repeating: 0, count: n)
        vDSP_conv(microphone, 1, playback, 1, &dots, 1, vDSP_Length(n), vDSP_Length(window))
        var micEnergy = vDSP.sumOfSquares(microphone.prefix(window))
        for i in 0..<n {
            if i > 0 {
                let old = microphone[i - 1]
                let new = microphone[i + window - 1]
                micEnergy += new * new - old * old
            }
            // Squared normalized correlation handles gain and polarity changes.
            if micEnergy > threshold && dots[i] * dots[i] > 0.93 * 0.93 * micEnergy * energy {
                return true
            }
        }
        return false
    }
}
