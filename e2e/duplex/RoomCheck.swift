import Accelerate
import AVFoundation
import Foundation

/// Offline speaker-room-microphone path, using the real playout ring and
/// residual stage. It does not attempt to emulate the proprietary Apple AEC.
struct RoomCheck {
    struct Trial {
        var sent = 0.0
        var residual = 0.0
        var voice = 0.0
        var received = 0.0
        var cross = 0.0
        var blocks = 0
        var maxMS = 0.0
        var erle: Double { 10 * log10(max(sent, 1e-15) / max(residual, 1e-15)) }
        var nearCorrelation: Double { cross / sqrt(max(voice * received, 1e-15)) }
    }

    private static func asPCM(_ samples: [Float]) -> EncodedPCM {
        let data = samples.map { Int16((max(-1, min(1, $0)) * 32767).rounded()).littleEndian }
            .withUnsafeBytes { Data($0) }
        return EncodedPCM(data: data, frames: samples.count,
                          rms: sqrt(vDSP.sumOfSquares(samples) / Float(samples.count)))
    }

    static func run(near: [Float], far: [Float], independent: Bool = false) throws -> [String: Any] {
        func evaluate(delay: Int, reflection: Float, talk: Bool, level: Float = 0.4, speaker: Bool = true, size: Int = 960) -> Trial {
            let output = HeadphoneBuffer()
            output.prepareForCall(speaker: speaker)
            var room: [Float] = []
            let n = size
            var result = Trial()
            var rendered = [Float](repeating: 0, count: n)
            let duration = max(near.count, far.count) + 24000
            func at(_ samples: [Float], _ i: Int) -> Float {
                samples.indices.contains(i) ? samples[i] : 0
            }
            for start in stride(from: 0, to: duration, by: n) {
                let now = 100.0 + Double(start) / 48000
                let source = (0..<n).map { at(far, start + $0) }
                for i in stride(from: 0, to: n, by: 960) {
                    output.enqueue(asPCM(Array(source[i..<min(n, i + 960)])).data, now: now)
                }
                _ = output.render(&rendered, frames: n, now: now)
                room += rendered
                var mic = [Float](repeating: 0, count: n)
                for i in 0..<n {
                    let k = start + i
                    let echo = level * at(room, k - delay) + reflection * at(room, k - delay - 691)
                    let user = talk ? at(near, k) : 0
                    mic[i] = echo + user
                    result.sent += Double(echo * echo)
                }
                let pcm = asPCM(mic)
                let begin = ProcessInfo.processInfo.systemUptime
                let clean = output.reference.process(pcm, now: now)
                result.maxMS = max(result.maxMS, 1000 * (ProcessInfo.processInfo.systemUptime - begin))
                clean.data.withUnsafeBytes { bytes in
                    for i in 0..<n {
                        let user = talk ? Double(at(near, start + i)) : 0
                        let value = Double(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self).littleEndian) / 32768
                        result.residual += (value - user) * (value - user)
                        result.voice += user * user
                        result.received += value * value
                        result.cross += user * value
                    }
                }
            }
            result.blocks = output.reference.correctedBlocks
            return result
        }
        // A second pair of sentences protects independent speech, including
        // short voiced syllables that can match one another by accident.
        if independent {
            var records: [[String: Any]] = []
            var qualified = true
            for size in [960, 1920, 4800] {
                for delay in [1153, 4213, 8119] {
                    let d = evaluate(delay: delay, reflection: 0, talk: false, level: 0.31, size: size)
                    let r = evaluate(delay: delay, reflection: -0.085, talk: false, level: 0.41, size: size)
                    let v = evaluate(delay: delay, reflection: 0, talk: true, level: 0, size: size)
                    let t = evaluate(delay: delay, reflection: -0.04, talk: true, level: 0.16, size: size)
                    let ok = d.sent > 0.1 && r.sent > 0.1 && d.erle > 18 && r.erle > 10 &&
                        v.blocks == 0 && v.nearCorrelation > 0.995 && t.nearCorrelation > 0.93
                    qualified = qualified && ok
                    records.append([
                        "frames": size, "delay_frames": delay, "direct_db": d.erle, "two_path_db": r.erle,
                        "unrelated_blocks_changed": v.blocks, "user_only_corr": v.nearCorrelation,
                        "double_talk_corr": t.nearCorrelation, "max_ms": max(d.maxMS, r.maxMS, v.maxMS, t.maxMS),
                        "passed": ok
                    ])
                }
            }
            let result: [String: Any] = ["passed": qualified, "holdout": records, "apple_hardware_aec_measured": false]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: "artifacts/duplex-holdout.json"), options: .atomic)
            print("Independent speech and room paths:", records.count, "passed:", qualified)
            return result
        }
        let direct = evaluate(delay: 3197, reflection: 0, talk: false)
        let reflected = evaluate(delay: 5861, reflection: -0.10, talk: false)
        let together = evaluate(delay: 3197, reflection: -0.03, talk: true, level: 0.18)
        let alone = evaluate(delay: 3197, reflection: 0, talk: true, level: 0)
        let external = evaluate(delay: 3197, reflection: 0, talk: false, speaker: false)
        let passed = direct.sent > 0.1 && reflected.sent > 0.1 && direct.erle > 18 && reflected.erle > 10 &&
            direct.blocks >= 8 && together.nearCorrelation > 0.93 && alone.nearCorrelation > 0.995 && alone.blocks == 0 &&
            external.blocks == 0 && abs(external.erle) < 0.05
        let values: [String: Any] = [
            "method": "synthetic Chinese speech, in-memory speaker and two delayed room paths",
            "apple_hardware_aec_measured": false,
            "passed": passed,
            "direct_erle_db": direct.erle, "reflected_erle_db": reflected.erle,
            "double_talk_near_correlation": together.nearCorrelation,
            "unrelated_near_correlation": alone.nearCorrelation,
            "speaker_corrections": direct.blocks, "headphone_corrections": external.blocks,
            "unrelated_corrections": alone.blocks, "double_talk_corrections": together.blocks,
            "worst_processing_ms_per_20ms": [direct, reflected, together, alone, external].map(\.maxMS).max() ?? 0
        ]
        let data = try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: "artifacts/duplex-acoustic.json"), options: .atomic)
        print(String(decoding: data, as: UTF8.self))
        return values
    }
}
