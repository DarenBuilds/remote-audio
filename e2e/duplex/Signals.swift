import Foundation
import AVFoundation
import Network

/// In-memory test sources only. No route to a hardware output or live mic.
enum TestSignal {
    static let microphone = 643.0
    static let assistant = 1217.0
    static let unrelated = 2381.0

    static func block(_ frequency: Double, offset: Int, frames: Int = 960, rate: Double = 48000,
                      channels: AVAudioChannelCount = 1, interleaved: Bool = false) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                   channels: channels, interleaved: interleaved)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames + 64))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let count = Int(channels)
        for index in 0..<frames {
            let v = Float(0.25 * sin(2 * .pi * frequency * Double(offset + index) / rate))
            for c in 0..<count {
                if interleaved { buffer.floatChannelData![0][index * count + c] = v }
                else { buffer.floatChannelData![c][index] = v }
            }
        }
        return buffer
    }
}

struct SignalMeter {
    private(set) var total = 0
    private(set) var detected = 0
    private(set) var mic = 0.0
    private(set) var reply = 0.0
    private(set) var other = 0.0

    mutating func add(_ buffer: AVAudioPCMBuffer) {
        let samples = buffer.floatChannelData![0]
        let count = Int(buffer.frameLength)
        guard count >= 256 else { return }
        total += 1
        let rate = buffer.format.sampleRate
        // Hann window limits leakage at buffer boundaries and short dropouts.
        func amplitude(_ frequency: Double) -> Double {
            var real = 0.0, imaginary = 0.0
            let step = 2 * Double.pi * frequency / rate
            for n in 0..<count {
                let w = 0.5 - 0.5 * cos(2 * .pi * Double(n) / Double(count - 1))
                let v = w * Double(samples[n])
                real += v * cos(step * Double(n))
                imaginary -= v * sin(step * Double(n))
            }
            return 4 * hypot(real, imaginary) / Double(count)
        }
        let up = amplitude(TestSignal.microphone)
        let down = amplitude(TestSignal.assistant)
        let unrelated = amplitude(TestSignal.unrelated)
        guard max(up, down, unrelated) > 0.035 else { return }
        detected += 1
        mic += up
        reply += down
        other += unrelated
    }

    var uplinkOnly: Bool { detected >= 10 && mic > 0.09 * Double(detected) && max(reply, other) < 0.02 * mic }
    var replyOnly: Bool { detected >= 10 && reply > 0.08 * Double(detected) && max(mic, other) < 0.02 * reply }
    var values: [String: Any] {
        let n = Double(max(1, detected))
        return ["blocks": total, "audible_blocks": detected, "mic_amplitude": mic / n, "assistant_amplitude": reply / n,
                "unrelated_amplitude": other / n, "uplink_only": uplinkOnly, "reply_only": replyOnly]
    }
}

enum LocalFixture {
    // Test-only fixed bytes, never loaded by a product target. Only the host
    // loopback interface is permitted. No Keychain or real device is involved.
    static let pair = Pairing(host: "127.0.0.1", port: 55419, key: String(repeating: "57", count: 32), name: "Mac")
    static func listener(_ pair: Pairing) throws -> NWListener {
        guard pair.host == "127.0.0.1", let port = NWEndpoint.Port(rawValue: pair.port) else { throw MicError.message("loopback only") }
        let params = try micParameters(pair)
        params.includePeerToPeer = false
        params.requiredInterfaceType = .loopback
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        return try NWListener(using: params)
    }
    static func allow(_ peer: NWEndpoint) -> Bool {
        if case .hostPort(.ipv4(let ip), _) = peer { return ip.rawValue == Data([127, 0, 0, 1]) }
        return false
    }
}
