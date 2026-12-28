import AVFoundation
import Accelerate
import Network

// Public, fictional test lines. AVSpeechSynthesizer.write delivers buffers
// to memory only. No AVAudioSession, replay, HAL device, mic or audio files.
final class OfflineVoice {
    private let tts = AVSpeechSynthesizer()
    func synthesize(_ text: String, completed: @escaping ([Float]) -> Void) {
        let phrase = AVSpeechUtterance(string: text)
        guard let voice = AVSpeechSynthesisVoice(language: "zh-CN") else { fatalError("Local Chinese voice unavailable") }
        phrase.voice = voice
        let convert = PCMEncoder()
        var result: [Float] = []
        var ended = false
        tts.write(phrase) { buffer in
            guard let b = buffer as? AVAudioPCMBuffer, !ended else { return }
            if b.frameLength <= 1 {
                ended = true
                let output = result
                DispatchQueue.main.async { completed(output) }
                return
            }
            guard let pcm = convert.encode(b) else { return }
            pcm.data.withUnsafeBytes { bytes in
                for n in 0..<pcm.frames {
                    result.append(Float(bytes.loadUnaligned(fromByteOffset: n * 2, as: Int16.self).littleEndian) / 32768)
                }
            }
        }
    }
}

func voiceBlock(_ samples: [Float], offset: Int) -> AVAudioPCMBuffer {
    let block = AVAudioPCMBuffer(pcmFormat: HeadphoneBuffer.format, frameCapacity: 960)!
    block.frameLength = 960
    let ptr = block.floatChannelData![0]
    for i in 0..<960 {
        let index = offset + i
        ptr[i] = samples.indices.contains(index) ? samples[index] : 0
    }
    return block
}

// Compare waveforms over a bounded range of codec/queue delays, reducing
// the signal to 4 kHz by averaging each group of twelve samples.
func similarity(_ reference: [Float], _ captured: [Float]) -> (match: Float, lagMS: Float) {
    func reduced(_ input: [Float]) -> [Float] {
        var output: [Float] = []
        for i in stride(from: 0, through: input.count - 12, by: 12) {
            var sum: Float = 0
            for j in 0..<12 { sum += input[i+j] }
            output.append(sum / 12)
        }
        return output
    }
    let ref = reduced(reference)
    let actual = reduced(captured)
    guard ref.count > 512 && actual.count >= ref.count else { return (0, 0) }
    var score: Float = 0, lag = 0
    let norm = sqrt(vDSP.sumOfSquares(ref) * vDSP.sumOfSquares(actual))
    guard norm > 0.0001 else { return (0, 0) }
    actual.withUnsafeBufferPointer { ptr in
        for i in 0...min(2600, actual.count - ref.count) {
            var dot: Float = 0
            vDSP_dotpr(ref, 1, ptr.baseAddress!.advanced(by: i), 1, &dot, vDSP_Length(ref.count))
            if abs(dot) / norm > score { score = abs(dot) / norm; lag = i }
        }
    }
    return (score, Float(lag) * 0.25)
}

final class SpeechMicSink: MicSink {
    var level: ((Float) -> Void)?
    let renderer = AudioOutput()
    var renderedSamples: Int { renderer.renderedSamples }
    var receivedSamples: Int { renderer.receivedSamples }
    var droppedPackets: Int { renderer.droppedPackets }
    var result: [Float] = []
    func start(device: OutputDevice) throws { renderer.startOffline() }
    func write(_ data: Data) {
        renderer.write(data)
        let frames = AVAudioFrameCount(data.count / 2)
        let buffer = AVAudioPCMBuffer(pcmFormat: HeadphoneBuffer.format, frameCapacity: frames)!
        buffer.frameLength = frames
        renderer.renderOffline(buffer)
        result += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(frames))
    }
    func stop() { renderer.stop() }
    func flush() { renderer.flush() }
}

final class SpeechApp: AssistantCapture {
    var pump: TapPump?
    func start(_ app: AssistantApp, silenceLocal: Bool, report: @escaping (CaptureEvent) -> Void) {
        guard app == .chatGPT else { fatalError("wrong fixture application") }
        pump = try! TapPump(format: HeadphoneBuffer.format, report: report)
        report(.started)
    }
    func stopReporting(_ completion: @escaping (Bool) -> Void) {
        pump?.cancel(); pump = nil; completion(true)
    }
}

@main final class Conversation {
    let voice = OfflineVoice()
    let micSink = SpeechMicSink()
    let headphones = HeadphoneBuffer()
    let app = SpeechApp()
    let encoder = try! AACEncoder()
    var mic: [Float] = []
    var reply: [Float] = []
    var heard: [Float] = []
    var wire: Wire!
    var listener: Receiver!
    var player: ReturnPlayer!
    var timer: DispatchSourceTimer?
    var index = 0
    var reported = false
    var startedCapture = false
    var startedPlaying = false
    var underruns = 0
    private var soloPassed = false
    private var soloMatch: Float = 0
    private var soloSamples = 0
    private var soloReceived = 0

    static func main() {
        let conversation = Conversation()
        conversation.voice.synthesize("青竹四七，海鸥九二。") { samples in
            conversation.mic = samples
            conversation.voice.synthesize("收到，今天一切正常。") { samples in
                conversation.reply = samples
                conversation.voice.synthesize("现在是下午三点，帮我把会议改到星期四。") { user in
                    conversation.voice.synthesize("好的，稍等一下，我来查看可用的时间。") { answer in
                        do {
                            let extra = try RoomCheck.run(near: user, far: answer, independent: true)
                            guard extra["passed"] as? Bool == true else {
                                conversation.finish("independent speech test failed")
                                return
                            }
                            try conversation.start()
                        } catch { conversation.finish("startup failed") }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { conversation.finish("timeout") }
        RunLoop.main.run()
    }

    func start() throws {
        guard mic.count > 48000 && reply.count > 48000 else { finish("empty local speech"); return }
        let room = try RoomCheck.run(near: mic, far: reply)
        guard room["passed"] as? Bool == true else { finish("speaker room checks failed"); return }
        var p = try Pairing.fresh(host: "127.0.0.1", name: "Offline speech")
        p.port = 55421
        let assistant = ReturnController { self.app }
        listener = Receiver(pairing: p, output: micSink, assistant: assistant, deviceList: { [OfflineMicSink.device] },
                            makeListener: LocalFixture.listener, allowPeer: LocalFixture.allow, diagnostics: false)
        listener.start()
        wire = Wire(NWConnection(host: "127.0.0.1", port: 55421, using: try micParameters(p)))
        player = ReturnPlayer(output: headphones, enabled: true) { kind, data in self.wire.send(kind, data) }
        wire.onReady = {
            let hello = Hello(name: "Offline speech", duplex: DuplexOffer(session: UUID()))
            self.wire.send(1, try! JSONEncoder().encode(hello))
        }
        wire.onHeartbeat = { self.player.heartbeat() }
        wire.onFrame = { kind, data in
            if kind == AudioKind.status { self.player.receiveStatus(data) }
            if kind == AudioKind.downlink { self.player.receiveAudio(data) }
            if kind == 3 { self.finish("unexpected stop") }
        }
        wire.start()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.1, repeating: .milliseconds(20))
        t.setEventHandler { self.tick() }
        timer = t
        t.resume()
    }

    func tick() {
        guard listener.assistant.available else { return }
        if !listener.assistant.armed {
            guard !startedCapture else { finish("normal speech stopped the return channel"); return }
            startedCapture = true
            listener.assistant.choose(.chatGPT)
            listener.assistant.start()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let result = try? encoder.encode(voiceBlock(mic, offset: index)) {
            for packet in result.packets { wire.send(AudioKind.uplink, audioEnvelope(packet, uptime: now)) }
        }
        // First speak the entire passphrase with a silent application. Exercise
        // the real tap pump, codec, wire and output boundary on every tick.
        let source = voiceBlock(soloPassed ? reply : [], offset: index)
        app.pump?.submit(source.audioBufferList, stamp: now)
        var block = [Float](repeating: 0, count: 960)
        let n = headphones.render(&block, frames: 960, now: now)
        if !soloPassed {
            soloSamples += block.count
            soloReceived = player.decoded
            guard n == 0, block.allSatisfy({ $0 == 0 }), soloReceived == 0,
                  listener.assistant.frameCount == 0, player.stream == 0 else {
                finish("heard audio with a silent assistant")
                return
            }
            index += 960
            if index >= mic.count + 48000 {
                soloMatch = similarity(mic, micSink.result).match
                guard soloMatch > 0.65 else { finish("missing solo microphone passphrase"); return }
                soloPassed = true
                micSink.result.removeAll(keepingCapacity: true)
                index = 0
            }
            return
        }
        if startedPlaying && n < 960 { underruns += 1 }
        if n > 0 { startedPlaying = true }
        heard += block
        index += 960
        if index > max(mic.count, reply.count) + 48000 { finish(nil) }
    }

    // Negative control. Feed the decoded voice back 120 ms late, attenuated
    // and polarity-inverted, like an app with mic monitoring turned on.
    func detectsMonitoring() -> Bool {
        guard micSink.result.count > 20000 else { return false }
        var guardrail = MonitorGuard()
        var sampler = MonitorGuard.Trace()
        let convert = PCMEncoder()
        let attenuated = micSink.result.map { -0.45 * $0 }
        for offset in stride(from: 0, to: micSink.result.count, by: 960) {
            let stamp = Double(offset) / 48000
            let up = convert.encode(voiceBlock(micSink.result, offset: offset))!
            let loop = convert.encode(voiceBlock(attenuated, offset: offset - 5760))!
            guardrail.noteMicrophone(up.data, at: stamp)
            if guardrail.check(sampler.reduce(loop.data), at: stamp) == .stop { return true }
        }
        return false
    }

    func finish(_ failure: String?) {
        guard !reported else { return }
        reported = true
        timer?.cancel()
        wire?.finish()
        player?.close()
        listener?.stop()
        let up = similarity(mic, micSink.result)
        let down = similarity(reply, heard)
        let leak = similarity(mic, heard)
        let reverse = similarity(reply, micSink.result)
        let caught = detectsMonitoring()
        let ok = failure == nil && soloPassed && caught && underruns == 0 && up.match > 0.65 && down.match > 0.65 && leak.match < 0.20 && reverse.match < 0.20
        var report: [String: Any] = [
            "method": "local zh-CN synthesis, production DTLS + AAC, simulated tap and offline output",
            "solo_mic_to_mac": soloMatch, "solo_silent_headphone_samples": soloSamples,
            "solo_downlink_packets": soloReceived, "solo_passed": soloPassed,
            "mic_to_mac": up.match, "mic_to_headphones": leak.match,
            "reply_to_headphones": down.match, "reply_to_mac_input": reverse.match,
            "mic_sample_offset_ms": up.lagMS, "reply_sample_offset_ms": down.lagMS,
            "detected_delayed_monitor": caught, "playout_underruns": underruns,
            "passed": ok
        ]
        report["failure"] = failure
        try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/duplex-speech.json"), options: .atomic)
        print("Silent assistant: mic→Mac", soloMatch, "headphone packets", soloReceived, "silent samples", soloSamples)
        print("Speech matching: mic→Mac", up.match, "mic→headphones", leak.match,
              "reply→headphones", down.match, "reply→Mac input", reverse.match)
        exit(ok ? 0 : 1)
    }
}
