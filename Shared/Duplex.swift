import AVFoundation

// All protocol transitions run on Wire's main queue. A status renews the Mac's
// lease, a listen message renews the phone's. Audio never renews either lease.
private enum ReturnProtocol {
    static let version: UInt8 = 1
    static let lease: TimeInterval = 3.25
    static func number(_ value: UInt32) -> Data {
        var bytes = value.bigEndian
        return withUnsafeBytes(of: &bytes) { Data($0) }
    }
    static func number(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
    }
    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
}

typealias ReturnSend = (UInt8, Data) -> Void

/// Created only after an authenticated v4 HELLO with a supported extension.
final class ReturnSender {
    let session: UUID
    private let send: ReturnSend
    private let clock: () -> Double
    private var revision: UInt32 = 0
    private var sequence: UInt32 = 0
    private var lastRequest = -Double.infinity
    private var lastEnable = false
    private var initialReportsLeft = 0
    private var reportAfter = Double.infinity
    private var closed = false
    private(set) var stream: UInt32 = 0
    private(set) var listening = false
    private(set) var sent = 0
    var onListeningChanged: ((Bool) -> Void)?
    var onReport: ((PlaybackLink) -> Void)?
    let supportsReports: Bool
    let supportsTerminal: Bool
    private var probe: UInt32 = 0
    private var probedAt: Double?

    init?(offer: DuplexOffer?, clock: @escaping () -> Double = ReturnProtocol.now,
          send: @escaping ReturnSend) {
        guard let offer, offer.version == ReturnProtocol.version else { return nil }
        session = offer.session
        supportsReports = offer.feedbackVersion == 1
        supportsTerminal = offer.feedbackVersion == 1 && offer.stateVersion == 1 &&
            offer.terminalVersion == 1 && offer.wantsDuplex != nil
        self.clock = clock
        self.send = send
    }

    func heartbeat() {
        guard !closed else { return }
        if listening && clock() - lastRequest > ReturnProtocol.lease { setListening(false) }
        report()
        guard supportsReports else { return }
        let now = clock()
        if let probedAt, now - probedAt < ReturnProtocol.lease { return }
        probe &+= 1
        if probe == 0 { probe = 1 }
        probedAt = now
        send(AudioKind.playbackReport, Data([1]) + ReturnProtocol.number(probe))
    }

    func receiveReport(_ data: Data) {
        guard !closed, supportsReports, let stamp = probedAt, !data.isEmpty, data.count <= 512,
              let report = try? JSONDecoder().decode(PlaybackReport.self, from: data),
              report.valid, report.probe == probe else { return }
        let elapsed = clock() - stamp
        guard elapsed >= 0, elapsed <= ReturnProtocol.lease else { return }
        probedAt = nil
        onReport?(PlaybackLink(report: report, roundTripMS: Int((elapsed * 1000).rounded())))
    }

    func receiveListen(_ data: Data) {
        guard !closed, data.count == 6, data.first == ReturnProtocol.version,
              let flag = data.last, flag <= 1 else { return }
        let request = ReturnProtocol.number(data, 1)
        let enable = flag == 1
        guard request > 0, request >= revision, request != revision || enable == lastEnable else { return }
        let changed = request != revision
        // A skipped intermediate "off" packet must also invalidate the old tap.
        if changed && listening { setListening(false) }
        revision = request
        lastEnable = enable
        lastRequest = clock()
        setListening(enable)
        if changed { report() }
    }

    private func setListening(_ value: Bool) {
        guard listening != value else { return }
        listening = value
        if !value { endStream() }
        onListeningChanged?(value)
    }

    @discardableResult
    func beginStream() -> UInt32? {
        guard !closed, listening, clock() - lastRequest <= ReturnProtocol.lease else { return nil }
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        stream = sequence
        // One lost status must not cost the first second of a short reply.
        // Repeat the stream ID twice during the first few audio packets.
        initialReportsLeft = 2
        reportAfter = clock() + 0.04
        report()
        return stream
    }

    func endStream() {
        guard stream != 0 else { return }
        stream = 0
        report()
    }

    private func report() {
        guard !closed else { return }
        var data = Data([ReturnProtocol.version])
        data.append(ReturnProtocol.number(revision))
        data.append(ReturnProtocol.number(stream))
        var stamp = clock().bitPattern.bigEndian
        data.append(withUnsafeBytes(of: &stamp) { Data($0) })
        send(AudioKind.status, data)
    }

    func transmit(_ frame: AACFrame, stamp: Double, stream id: UInt32) {
        let now = clock()
        guard !closed, listening, stream != 0, stream == id,
              now - lastRequest <= ReturnProtocol.lease, stamp.isFinite,
              stamp <= now + 0.02, now - stamp <= 0.20,
              frame.cookie.count <= 512, !frame.packet.isEmpty, frame.packet.count <= 4082 - frame.cookie.count else { return }
        if initialReportsLeft > 0 && now >= reportAfter {
            initialReportsLeft -= 1
            reportAfter = now + 0.06
            report()
        }
        var payload = ReturnProtocol.number(id)
        payload.append(audioEnvelope(frame, uptime: stamp))
        send(AudioKind.downlink, payload)
        sent += 1
    }

    func close() {
        closed = true
        setListening(false)
        onListeningChanged = nil
        onReport = nil
    }
}

/// One receiver per connection. No decoder, reference clock or queued audio
/// survives a stop or a new stream. The speaker gate is checked before decoding.
final class ReturnPlayer {
    private let send: ReturnSend
    private let clock: () -> Double
    private let output: HeadphoneBuffer
    private var revision: UInt32 = 1
    private var lastStatus = -Double.infinity
    private var lastReport = -Double.infinity
    private var lastAudio = -Double.infinity
    private var offset = Double.infinity
    private var decoder: AACDecoder?
    private var audibleAtStart = 0
    private var decodedAtStart = 0
    var playedStream: UInt32? {
        guard stream != 0, enabled, supported, decoded > decodedAtStart,
              output.snapshot.audibleRenders > audibleAtStart else { return nil }
        return stream
    }
    private var closed = false
    private var budget = 10.0
    private var lastBudget: Double = 0
    private(set) var supported = false
    private(set) var enabled: Bool
    private(set) var stream: UInt32 = 0
    private(set) var decoded = 0
    private(set) var discarded = 0
    private(set) var failed = false
    var onState: (() -> Void)?
    var onLevel: ((Float) -> Void)?

    init(output: HeadphoneBuffer, enabled: Bool, clock: @escaping () -> Double = ReturnProtocol.now,
         send: @escaping ReturnSend) {
        self.output = output
        self.enabled = enabled
        self.clock = clock
        self.send = send
        lastBudget = clock()
        output.flush()
    }

    func setEnabled(_ value: Bool) {
        guard !closed, value != enabled || failed else { return }
        revision &+= 1
        if revision == 0 { revision = 1 }
        failed = false
        enabled = value
        resetStream()
        request()
        onState?()
    }

    private func request() {
        guard supported, !closed else { return }
        var data = Data([ReturnProtocol.version])
        data.append(ReturnProtocol.number(revision))
        data.append(enabled ? 1 : 0)
        send(AudioKind.listen, data)
    }

    func heartbeat() {
        guard !closed else { return }
        let now = clock()
        if supported && now - lastStatus > ReturnProtocol.lease {
            supported = false
            resetStream()
            onState?()
        }
        if now - lastAudio > 0.35 { onLevel?(0) }
        request()
    }

    func respond(to probe: Data, mode: PlaybackMode, voiceProcessing: Bool,
                 readiness: AudioReadiness? = nil, repairs: Int? = nil,
                 outputKind: ReplyOutput? = nil, gainDB: Int? = nil) {
        guard !closed, supported, probe.count == 5, probe.first == 1, clock() - lastReport >= 0.4 else { return }
        let stats = output.snapshot
        let message = PlaybackReport(probe: ReturnProtocol.number(probe, 1), mode: mode,
                                     voiceProcessing: voiceProcessing, queueFrames: stats.queued,
                                     decoded: decoded, rendered: stats.rendered, dropped: discarded,
                                     underruns: stats.underruns, overflows: stats.overflows,
                                     residualBlocks: output.reference.correctedBlocks, audibleRenders: stats.audibleRenders,
                                     readiness: readiness, repairs: repairs, output: outputKind, gainDB: gainDB,
                                     playedStream: mode.permitsAudio ? playedStream : nil)
        guard message.valid, let payload = try? JSONEncoder().encode(message), payload.count <= 512 else { return }
        lastReport = clock()
        send(AudioKind.playbackReport, payload)
    }

    func receiveStatus(_ data: Data) {
        guard !closed, data.count == 17, data.first == ReturnProtocol.version else { return }
        let echo = ReturnProtocol.number(data, 1)
        let id = ReturnProtocol.number(data, 5)
        let stamp = data.withUnsafeBytes { Double(bitPattern: $0.loadUnaligned(fromByteOffset: 9, as: UInt64.self).bigEndian) }
        guard stamp.isFinite, stamp >= 0, echo <= revision else { return }
        let first = !supported
        supported = true
        lastStatus = clock()
        if first { request() }
        let target = enabled && echo == revision ? id : 0
        if target != stream {
            resetStream()
            stream = target
            audibleAtStart = output.snapshot.audibleRenders
            decodedAtStart = decoded
            onState?()
        } else if first { onState?() }
        if stream != 0 { offset = min(offset, lastStatus - stamp) }
    }

    func receiveAudio(_ data: Data) {
        let now = clock()
        guard !closed, supported, enabled, stream != 0,
              now - lastStatus <= ReturnProtocol.lease, data.count >= 15, data.count <= 4096,
              ReturnProtocol.number(data, 0) == stream else { discarded += 1; return }
        // 48 kHz AAC-LC normally emits 46.875 packets/s. Allow jitter, but
        // bound decoder work even when a paired sender misbehaves.
        budget = min(10, budget + max(0, now - lastBudget) * 55)
        lastBudget = now
        guard budget >= 1 else { discarded += 1; return }
        budget -= 1
        guard let audio = TimedAAC(Data(data.dropFirst(4))) else { discarded += 1; return }
        let age = now - audio.uptime - offset
        guard age.isFinite, age >= -0.5, age < 0.35 else { discarded += 1; return }
        do {
            if decoder == nil { decoder = try AACDecoder() }
            guard let decoder else { return }
            let pcm = try decoder.decode(packet: audio.frame.packet, cookie: audio.frame.cookie)
            guard !pcm.isEmpty else { return }
            lastAudio = now
            decoded += 1
            let rms = output.enqueue(pcm, now: now)
            onLevel?(rms)
        } catch {
            // A failed or changed return codec must never tear down the mic.
            setEnabled(false)
            failed = true
            onState?()
        }
    }

    private func resetStream() {
        stream = 0
        decoder = nil
        offset = .infinity
        lastAudio = -.infinity
        output.flush()
        onLevel?(0)
    }

    func close() {
        closed = true
        supported = false
        enabled = false
        resetStream()
        onState = nil
        onLevel = nil
    }
}
