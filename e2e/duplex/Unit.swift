import AVFoundation
import CoreAudio
import Network
import SwiftUI

private final class StubCapture: AssistantCapture {
    var starts = 0
    var stops = 0
    var callbacks: [(CaptureEvent) -> Void] = []
    func start(_ app: AssistantApp, silenceLocal: Bool, report: @escaping (CaptureEvent) -> Void) {
        starts += 1
        callbacks.append(report)
        report(.started)
    }
    func stopReporting(_ completion: @escaping (Bool) -> Void) { stops += 1; completion(true) }
}

@main struct DuplexTests {
    static var successes: [String] = []
    static var failures: [String] = []
    static func check(_ name: String, _ value: Bool) {
        if value { successes.append(name) } else { failures.append(name) }
        print(value ? "PASS" : "FAIL", name)
    }

    static func addressAndApps() throws {
        check("only Tailscale IPv4 range", ["100.64.0.1", "100.64.0.5", "100.127.255.254"].allSatisfy(DuplexAddress.isTailnet))
        check("no wildcard, LAN, outside range, DNS or NUL", ["", "100.63.255.255", "100.128.0.1", "0.0.0.0", "127.0.0.1",
              "100.64.0.6\0.example", "mac.example", "192.168.0.0", "::1", "203.0.113.17"].allSatisfy { !DuplexAddress.isTailnet($0) })
        let pair = try Pairing.fresh(host: "100.64.0.7", name: "Test")
        check("private peer boundary", DuplexAddress.isPrivatePeer(.hostPort(host: "100.64.0.7", port: 1234)) &&
              !DuplexAddress.isPrivatePeer(.hostPort(host: "127.0.0.1", port: 1234)) &&
              !DuplexAddress.isPrivatePeer(.hostPort(host: "203.0.113.1", port: 1234)))
        check("isolated link and service", pair.duplexURL?.scheme == "remotemicduplex" &&
              Pairing.parse(pair.duplexURL!.absoluteString)?.secret == pair.secret &&
              PairStore.service != "cc.skylance.remotemic.pairing" && DuplexAddress.port != 48139)
        check("acknowledgement is not a PSK", pair.acknowledgement != pair.key &&
              Data(base64Encoded: pair.acknowledgement) != pair.secret)
        let pid = getpid() + 1
        check("selected assistant helper", AssistantApp.chatGPT.allows(bundle: "com.openai.codex.helper", owner: "com.openai.codex", pid: pid))
        check("embedded Skydive separately selected", AssistantApp.skydive.allows(bundle: "com.openai.sky.dive", owner: "com.openai.codex", pid: pid) &&
              !AssistantApp.chatGPT.allows(bundle: "com.openai.sky.dive", owner: "com.openai.codex", pid: pid))
        let unrelated = ["", "com.apple.Safari", "com.netease.uuremote", "com.openai.codex.fake", "com.openai.sky.CUAService",
                         "cc.skylance.remotemicrophone.mac", "org.example.remoteaudio.mac", "BlackHole"]
        check("reject UU, bridge, BlackHole and all unselected sources", AssistantApp.allCases.allSatisfy { app in
            unrelated.allSatisfy { !app.allows(bundle: $0, owner: $0, pid: pid) && !app.allows(bundle: $0, owner: "com.openai.codex", pid: pid) }
        })
        check("deny look-alike helper and self", !AssistantApp.chatGPT.allows(bundle: "com.openai.codex.helper", owner: "other", pid: pid) &&
              !AssistantApp.chatGPT.allows(bundle: "com.openai.codex.helper", owner: "com.openai.codex", pid: getpid()))
        check("deny virtual, aggregate and BlackHole outputs", !TapTarget.physicalOutput(uid: "blackhole2ch", transport: kAudioDeviceTransportTypeUSB) &&
              !TapTarget.physicalOutput(uid: "other", transport: kAudioDeviceTransportTypeVirtual) &&
              !TapTarget.physicalOutput(uid: "Aggregate", transport: kAudioDeviceTransportTypeAggregate) &&
              TapTarget.physicalOutput(uid: "speakers", transport: kAudioDeviceTransportTypeBuiltIn))
        check("explicit device or verified idle helper only",
              TapTarget.matchesOutput(devices: [74], running: 1, output: 74) &&
              TapTarget.matchesOutput(devices: [], running: 0, output: 74) &&
              !TapTarget.matchesOutput(devices: [86], running: 0, output: 74) &&
              !TapTarget.matchesOutput(devices: [], running: nil, output: 74) &&
              !TapTarget.matchesOutput(devices: [], running: 1, output: 74) &&
              !TapTarget.matchesOutput(devices: nil, running: 0, output: 74))
        check("no split physical and loopback output", !TapTarget.matchesOutput(devices: [74, 86], running: 1, output: 74))
        // Replay the physical -> remote -> physical transition observed on
        // the voice client. Only a positively identified second listing of
        // the SAME active reader is an admissible explanation.
        func paired(_ devices: [AudioDeviceID]?, current: AudioDeviceID = 86,
                    uid: String = "BlackHole2ch_UID", transport: UInt32 = kAudioDeviceTransportTypeVirtual,
                    active: UInt32? = 1, reads: [AudioDeviceID]? = [86],
                    outputsActive: UInt32? = 1) -> TapTarget.OutputBinding {
            TapTarget.binding(devices: devices, running: outputsActive, output: 74, bridge: .init(
                selected: current, uid: uid, transport: transport, running: active, inputs: reads))
        }
        check("build 13 rejects the mixed listing without reader evidence",
              !TapTarget.matchesOutput(devices: [74, 86], running: 1, output: 74))
        check("only verified dual-role input may accompany physical output",
              paired([74,86]) == .primaryWithBridgeInput && paired([86,74]) == .primaryWithBridgeInput)
        check("physical to paired reader and back keeps one destination",
              [[74], [74,86], [86,74], [74]].map { paired($0.map(UInt32.init)) } ==
                [.primary,.primaryWithBridgeInput,.primaryWithBridgeInput,.primary])
        check("never tap a virtual stream by itself", paired([86]) == .noPrimary && !paired([86,86]).permitted)
        check("foreign virtual input never qualifies",
              !paired([74,86], uid: "BlackHole16ch_UID").permitted && !paired([74,86], uid: "").permitted)
        check("a different authorized input does not match",
              !paired([74,86], current: 8).permitted && !paired([74,86], reads: [8]).permitted)
        check("extra physical transport is not the active bridge",
              !paired([74,86], transport: kAudioDeviceTransportTypeBuiltIn).permitted)
        check("unknown or idle input cannot authorize a mixed list",
              !paired([74,86], active: nil).permitted && !paired([74,86], active: 0).permitted &&
              !paired([74,86], reads: nil).permitted && !paired([74,86], reads: []).permitted)
        check("no third device or active mixed mic may join",
              !paired([74,86,90]).permitted && !paired([74,86], reads: [86,90]).permitted &&
              !paired([74,90]).permitted)
        check("unknown output list and activity always fail",
              !paired([74,0]).permitted && !paired(nil).permitted && !paired([74,86], outputsActive: nil).permitted)
        check("normal active and idle client remain eligible",
              paired([74], reads: nil) == .primary && paired([], outputsActive: 0) == .idle)
        func source(_ items: [AssistantInputRoute.Reader]) -> AssistantInputRoute {
            AssistantInputRoute.assess(items, remote: 9, original: 8)
        }
        check("idle is not remote input", source([.init(running: 0, devices: [9])]) == .idle)
        check("unknown active input cannot prove origin", source([.init(running: 1, devices: nil)]) == .unknown &&
              source([.init(running: nil, devices: [9])]) == .unknown)
        check("all readers consume virtual device", source([.init(running: 1, devices: [9]),
              .init(running: 1, devices: [9])]) == .remote)
        check("reject mixed physical readers", source([.init(running: 1, devices: [9]),
              .init(running: 1, devices: [8])]) == .other && source([.init(running: 1, devices: [9, 8])]) == .other)
        check("restore observed at client", source([.init(running: 1, devices: [8])]) == .original)
        check("strict terminal frame direction", TerminalState(packet: Data([1,0,1])) == nil &&
              TerminalState(packet: Data([2,4])) == nil && TerminalState(packet: Data([1,255])) == nil &&
              TerminalState(stopPacket: Data([2,4])) == nil && TerminalState(stopPacket: Data([1])) == nil &&
              TerminalState(stopPacket: TerminalState.outputFailure.stopPacket) == .outputFailure)
        if #available(macOS 14.2, *) {
            // Build descriptions only. Never call AudioHardwareCreateProcessTap.
            let target = TapTarget(output: 101, uid: "fixture-speakers", objects: [123, 456])
            let desc = try AssistantTap.description(for: target)
            check("private inclusive device stream, exact IDs", desc.isPrivate && !desc.isExclusive &&
                  desc.deviceUID == target.uid && desc.stream == 0 && desc.processes == target.objects && desc.muteBehavior == .unmuted)
            let exclusive = try AssistantTap.description(for: target, silenceLocal: true)
            check("silence only the selected apps for the lifetime of the reader",
                  AssistantTap.confirmsIsolation(exclusive, target: target) &&
                  !AssistantTap.confirmsIsolation(desc, target: target))
            exclusive.isExclusive = true
            check("deny system-wide exclusion description", !AssistantTap.confirmsIsolation(exclusive, target: target))
            exclusive.isExclusive = false
            exclusive.processes = [123]
            check("reject changed installed process set", !AssistantTap.confirmsIsolation(exclusive, target: target))
            let empty = TapTarget(output: 101, uid: "fixture-speakers", objects: [])
            check("no empty global fallback", (try? AssistantTap.description(for: empty)) == nil)
            let virtual = TapTarget(output: 101, uid: "BlackHole_2ch", objects: [123])
            check("no BlackHole fallback", (try? AssistantTap.description(for: virtual)) == nil)
        }
    }

    static func negotiateAndStop() throws {
        let legacy = try JSONEncoder().encode(Hello(name: "legacy"))
        check("legacy v4 has no extension", try JSONDecoder().decode(Hello.self, from: legacy).duplex == nil)
        let offer = DuplexOffer(session: UUID())
        struct LegacyHello: Decodable { let version: Int; let sampleRate: Int; let name: String }
        let fresh = try JSONEncoder().encode(Hello(name: "new", duplex: offer))
        check("legacy decoder accepts extended HELLO", try JSONDecoder().decode(LegacyHello.self, from: fresh).version == 4)
        check("old peer cannot start downlink", ReturnSender(offer: nil) { _, _ in } == nil)
        check("unknown extension cannot start downlink", ReturnSender(offer: DuplexOffer(version: 2, session: UUID())) { _, _ in } == nil)
        var now = 100.0
        var uplink: [(UInt8, Data)] = []
        var downlink: [(UInt8, Data)] = []
        let output = HeadphoneBuffer()
        let client = ReturnPlayer(output: output, enabled: true, clock: { now + 751 }) { uplink.append(($0, $1)) }
        let server = ReturnSender(offer: offer, clock: { now }) { downlink.append(($0, $1)) }!
        client.heartbeat()
        check("no new frames to an unconfirmed Mac", uplink.isEmpty)
        client.receiveStatus(Data([1]))
        server.receiveListen(Data([1, 0, 0, 0, 1, 127]))
        check("malformed controls ignored", !server.listening && !client.supported && server.beginStream() == nil)
        server.heartbeat()
        client.receiveStatus(downlink.last!.1)
        check("explicit capability response", downlink.last!.0 == AudioKind.status && uplink.last?.0 == AudioKind.listen)
        server.receiveListen(uplink.last!.1)
        let id = server.beginStream()!
        client.receiveStatus(downlink.last!.1)
        let encoder = try AACEncoder()
        let generated = try encoder.encode(TestSignal.block(TestSignal.assistant, offset: 0, frames: 9600))!.packets
        check("real AAC output", generated.count >= 5)
        let first = generated[0]
        let count = downlink.count
        server.transmit(first, stamp: now - 1, stream: id)
        server.transmit(first, stamp: now, stream: id &+ 1)
        check("old and wrong-stream outbound audio dropped", count == downlink.count)
        for frame in generated {
            now += 0.021
            server.transmit(frame, stamp: now, stream: id)
            client.receiveAudio(downlink.last!.1)
        }
        check("independent clock anchors and decode", client.decoded > 3 && output.snapshot.queued > 0)
        check("decode alone cannot confirm a reply", client.playedStream == nil)
        var sound = [Float](repeating: 0, count: 4096)
        _ = output.render(&sound, frames: sound.count, now: now + 751)
        check("current stream acknowledged only after audible render", client.playedStream == id)
        let sent = downlink.dropFirst(count)
        check("separate frame kinds", sent.filter { $0.0 == AudioKind.downlink }.count == generated.count &&
              sent.allSatisfy { $0.0 == AudioKind.downlink || $0.0 == AudioKind.status })
        let valid = downlink.last!.1
        let before = client.decoded
        var wrong = valid
        wrong[0] ^= 1
        client.receiveAudio(wrong)
        client.receiveAudio(Data(repeating: 0, count: 5000))
        client.receiveAudio(Data(valid.prefix(14)))
        now += 0.7
        client.receiveAudio(valid)
        check("stale, malformed, wrong-generation packets discarded", client.decoded == before && client.discarded == 4)
        client.setEnabled(false)
        check("local off flushes before a network round trip", output.snapshot.queued == 0 && client.stream == 0)
        let requestOff = uplink.last!.1
        client.setEnabled(true)
        server.receiveListen(uplink.last!.1)
        check("lost intermediate off still invalidates old stream", server.stream == 0 && server.listening)
        server.receiveListen(requestOff)
        check("late obsolete control ignored", server.listening)
        let next = server.beginStream()!
        client.receiveStatus(downlink.last!.1)
        client.receiveAudio(valid)
        check("earlier audible counters do not prove resumed playback", client.playedStream == nil)
        check("old generation cannot cross restart", client.stream == next && next != id && client.decoded == before)
        server.transmit(first, stamp: now, stream: next)
        let repeated = downlink.last!.1
        for _ in 0..<200 { client.receiveAudio(repeated) }
        check("compressed burst rate limited", client.decoded - before <= 10 && client.discarded > 180)
        now += 4
        let beforeExpiry = downlink.count
        server.transmit(first, stamp: now, stream: next)
        check("expired remote lease prevents send immediately", beforeExpiry == downlink.count)
        server.heartbeat()
        client.heartbeat()
        check("heartbeat lapse tears down both streams", !client.supported && !server.listening && server.stream == 0 && output.snapshot.queued == 0)
        client.close()
        server.close()
        let finalCount = uplink.count + downlink.count
        client.receiveStatus(downlink.last!.1)
        server.receiveListen(uplink.last!.1)
        server.heartbeat()
        check("no revival after close", uplink.count + downlink.count == finalCount && !server.listening && !client.supported)
    }

    static func healthReports() throws {
        let passive = StubCapture()
        let controller = ReturnController { passive }
        var now = 20.0
        var downstream: [(UInt8, Data)] = []
        var upstream: [(UInt8, Data)] = []
        let original = ReturnSender(offer: DuplexOffer(session: UUID()), clock: { now }) {
            downstream.append(($0, $1))
        }!
        original.heartbeat()
        check("build 8 receives no new feedback frames", downstream.count == 1 && downstream[0].0 == AudioKind.status)
        original.close()
        downstream.removeAll()
        let offer = DuplexOffer(session: UUID(), feedbackVersion: 1)
        let server = ReturnSender(offer: offer, clock: { now }) { downstream.append(($0, $1)) }!
        let client = ReturnPlayer(output: HeadphoneBuffer(), enabled: false, clock: { now + 180 }) {
            upstream.append(($0, $1))
        }
        controller.connected(server)
        controller.choose(.chatGPT)
        let probe = downstream.first { $0.0 == AudioKind.playbackReport }!.1
        client.respond(to: probe, mode: .speaker, voiceProcessing: true)
        check("v1 playback probe needs a negotiated downlink", upstream.isEmpty)
        client.receiveStatus(downstream.first { $0.0 == AudioKind.status }!.1)
        server.receiveListen(upstream.last!.1)
        controller.start()
        client.respond(to: probe, mode: .speaker, voiceProcessing: false)
        check("cannot report an unprotected speaker", !upstream.contains { $0.0 == AudioKind.playbackReport })
        client.respond(to: probe, mode: .off, voiceProcessing: true)
        let answer = upstream.last!.1
        let count = upstream.count
        client.respond(to: probe, mode: .off, voiceProcessing: true)
        check("probe responses rate limited", upstream.count == count)
        now += 0.082
        server.receiveReport(Data(repeating: 27, count: 513))
        check("malformed feedback has no state effect", controller.link == nil && passive.starts == 0)
        server.receiveReport(answer)
        check("Mac distinguishes iPad off from permission failure and measures RTT",
              controller.link?.roundTripMS == 82 && controller.waitingForPlayback && controller.status.contains("双向通话") &&
              controller.link?.report.mode == .off && passive.starts == 0)
        now += 1
        server.heartbeat()
        server.receiveReport(answer)
        check("replayed report ignored", controller.link?.roundTripMS == 82 && passive.starts == 0)
        check("build 9 feedback without readiness still decodes", controller.link?.report.readiness == nil)
        let recoveryProbe = downstream.last!.1
        let oldCount = upstream.count
        client.respond(to: recoveryProbe, mode: .speaker, voiceProcessing: true, readiness: .repairing, repairs: 1)
        client.respond(to: recoveryProbe, mode: .off, voiceProcessing: true, readiness: .repairing, repairs: 7)
        check("invalid readiness and out of range repairs rejected", upstream.count == oldCount)
        client.respond(to: recoveryProbe, mode: .off, voiceProcessing: false, readiness: .repairing, repairs: 1)
        server.receiveReport(upstream.last!.1)
        check("repairing is distinct from a user opt-out", controller.status.contains("恢复音频") &&
              controller.link?.report.repairs == 1 && passive.starts == 0 && !controller.available)
        now += 1
        server.heartbeat()
        let next = downstream.last!.1
        client.respond(to: next, mode: .speaker, voiceProcessing: true, readiness: .ready, repairs: 1)
        server.receiveReport(upstream.last!.1)
        check("healthy speaker report alone cannot authorize capture", controller.link?.report.mode == .speaker &&
              !controller.available && passive.starts == 0)
        client.setEnabled(true)
        server.receiveListen(upstream.last!.1)
        check("explicit arm starts once after consent", passive.starts == 1 && controller.armed && !controller.waitingForPlayback)
        controller.disconnected(explicit: true)
        check("disconnect discards route and permission", controller.link == nil && passive.stops == 1 &&
              !controller.canStart && !controller.armed)
        client.close()
    }

    static func selectionAndConsent() throws {
        let stub = StubCapture()
        let controller = ReturnController { stub }
        let offer = DuplexOffer(session: UUID())
        var now = 200.0
        var frames = 0
        func peer(_ offer: DuplexOffer) -> ReturnSender {
            let sender = ReturnSender(offer: offer, clock: { now }) { kind, _ in
                if kind == AudioKind.downlink { frames += 1 }
            }!
            controller.connected(sender)
            return sender
        }
        let sender = peer(offer)
        let on = Data([1, 0, 0, 0, 1, 1])
        controller.start()
        controller.choose(.chatGPT)
        check("Mac action available after selection, even before iPad listens", controller.canStart && stub.starts == 0)
        controller.start()
        check("arming never captures a disabled iPad", controller.waitingForPlayback && stub.starts == 0)
        controller.stop()
        sender.receiveListen(on)
        check("explicit action required", stub.starts == 0 && controller.canStart)
        controller.start()
        check("one explicit start", stub.starts == 1 && controller.armed)
        let old = stub.callbacks.last!
        old(.failed("权限拒绝"))
        check("permission denied only disables return", !controller.armed && sender.stream == 0 && controller.available && stub.stops == 1)
        sender.receiveListen(on)
        controller.heartbeat()
        check("permission denial not retried", stub.starts == 1)
        controller.start()
        let stale = stub.callbacks.last!
        controller.choose(.classic)
        stale(.audio([AACFrame(packet: Data([1]), cookie: Data())], 0.3, now))
        check("app change stops and fences queued callbacks", !controller.armed && stub.stops == 2 && frames == 0)
        controller.choose(.chatGPT)
        controller.start()
        now += 5
        controller.heartbeat()
        check("expired playback lease stops capture", stub.stops == 3 && !controller.available)
        sender.receiveListen(on)
        check("same-session resume after loss", stub.starts == 4)
        controller.disconnected(explicit: false)
        let replacement = peer(offer)
        replacement.receiveListen(on)
        check("same-session reconnect resumes once", stub.starts == 5 && stub.stops == 4)
        controller.disconnected(explicit: false)
        let other = peer(DuplexOffer(session: UUID()))
        other.receiveListen(on)
        check("different session has no consent", !controller.armed && stub.starts == 5 && stub.stops == 5)
        controller.start()
        controller.disconnected(explicit: true)
        other.receiveListen(on)
        check("explicit stop revokes intent", !controller.armed && !controller.available && stub.stops == 6)
    }

    static func monitor() {
        let capture = StubCapture()
        let controller = ReturnController { capture }
        var sent = 0
        var now = ProcessInfo.processInfo.systemUptime
        let sender = ReturnSender(offer: DuplexOffer(session: UUID()), clock: { now }) { kind, _ in
            if kind == AudioKind.downlink { sent += 1 }
        }!
        controller.connected(sender)
        sender.receiveListen(Data([1, 0, 0, 0, 1, 1]))
        controller.choose(.chatGPT)
        controller.start()
        let callback = capture.callbacks.last!
        let packet = AACFrame(packet: Data([2]), cookie: Data())
        callback(.audio([packet], 0, now, trace: [Float](repeating: 0, count: 40)))
        check("silent permission fallback starts no stream", sender.stream == 0 && sent == 0 && controller.armed)
        var trace = MonitorGuard.Trace()
        let convert = PCMEncoder()
        for i in 0..<12 {
            now += 0.02
            let up = convert.encode(TestSignal.block(TestSignal.microphone, offset: i * 960))!
            controller.noteMicrophone(up.data, at: now)
            let down = convert.encode(TestSignal.block(TestSignal.assistant, offset: i * 960))!
            callback(.audio([packet], down.rms, now, trace: trace.reduce(down.data)))
        }
        check("different simultaneous signals pass", sent == 12 && controller.armed && sender.stream != 0)
        for i in 12..<24 {
            now += 0.02
            let up = convert.encode(TestSignal.block(TestSignal.microphone, offset: i * 960))!
            controller.noteMicrophone(up.data, at: now)
            callback(.audio([packet], up.rms, now, trace: trace.reduce(up.data)))
        }
        check("direct monitoring trips safety cutoff", !controller.armed && sender.stream == 0 && capture.stops == 1 && sent < 20)
        check("cutoff leaves mic connection available", sender.listening && controller.available && controller.canStart)
    }

    static func levelsAndQueues() throws {
        let buffer = HeadphoneBuffer()
        let high = [Int16](repeating: .max, count: 1024).withUnsafeBytes { Data($0) }
        for _ in 0..<25 { buffer.enqueue(high, now: 10) }
        check("149 ms playback bound and oldest-first overflow trim", buffer.snapshot.queued <= HeadphoneBuffer.capacity && buffer.snapshot.overflows > 0)
        var samples = [Float](repeating: -1, count: 1024)
        let n = buffer.render(&samples, frames: 1024, now: 10.1)
        check("playback peak limiter", n == 1024 && samples.allSatisfy { $0 <= HeadphoneBuffer.peak && $0 > 0.7 })
        _ = buffer.render(&samples, frames: 1024, now: 11)
        check("stale playback is silence", samples.allSatisfy { $0 == 0 } && buffer.snapshot.queued == 0)
        buffer.enqueue(high, now: 12)
        buffer.flush()
        _ = buffer.render(&samples, frames: 1024, now: 12)
        check("explicit flush is silence", samples.allSatisfy { $0 == 0 })
        let silent = HeadphoneBuffer()
        for _ in 0..<3 { silent.enqueue(Data(repeating: 0, count: 2048), now: 1) }
        _ = silent.render(&samples, frames: 1024, now: 1.1)
        check("silent decoded frames are not evidence of audible playback", silent.snapshot.rendered > 0 &&
              silent.snapshot.audibleRenders == 0 && buffer.snapshot.audibleRenders == 1)
        let out = AudioOutput()
        out.startOffline(rate: 44100)
        out.write(high)
        let read = TestSignal.block(0, offset: 0, frames: 941, rate: 44100, channels: 2)
        out.renderOffline(read)
        check("BlackHole resampler covers both output channels", out.renderedSamples == 941 &&
              read.floatChannelData![0][870] > 0.99 && read.floatChannelData![1][870] > 0.99)
        out.stop()
        out.write(high)
        out.renderOffline(read)
        check("stopped BlackHole queue ignores writes", read.floatChannelData![0][0] == 0 && read.floatChannelData![1][0] == 0)
        let burst = AudioOutput()
        burst.startOffline()
        let down = HeadphoneBuffer()
        for i in 1...8 {
            let block = [Int16](repeating: Int16(i * 3000), count: 1024).withUnsafeBytes { Data($0) }
            burst.write(block)
            down.enqueue(block, now: 42)
        }
        let delivered = TestSignal.block(0, offset: 0, frames: 8000)
        burst.renderOffline(delivered)
        let channel = delivered.floatChannelData![0]
        check("uplink burst trims 512 excess samples, preserves the newest 160 ms",
              burst.renderedSamples == 7680 && burst.trimmedSamples == 512 && burst.droppedPackets == 1 &&
              channel[511] > 0.09 && channel[511] < 0.10 && channel[512] > 0.18 && channel[7679] > 0.7 && channel[7680] == 0)
        var latest = [Float](repeating: 0, count: 8192)
        let played = down.render(&latest, frames: 8192, now: 42)
        check("playback burst retains latest seven packets without discarding fresh speech",
              played == 7168 && latest[0] > 0.15 && latest[0] < 0.16 && latest[7167] > 0.60 && latest[7168] == 0)
        burst.stop()
        let tooShort = Data([0, 1])
        let badCookie = Data(repeating: 255, count: 20)
        let invalid = audioEnvelope(AACFrame(packet: Data([1]), cookie: Data()), uptime: .infinity)
        check("invalid envelope lengths and timestamps", TimedAAC(tooShort) == nil && TimedAAC(badCookie) == nil && TimedAAC(invalid) == nil)
        var meter = SignalMeter()
        for i in 0..<12 { meter.add(TestSignal.block(TestSignal.unrelated, offset: i * 960)) }
        check("negative control detects unrelated audio", meter.other > 1 && !meter.uplinkOnly && !meter.replyOnly)
        let encoder = PCMEncoder()
        let stereo = TestSignal.block(TestSignal.assistant, offset: 0, frames: 882, rate: 44100, channels: 2, interleaved: true)
        let encoded = encoder.encode(stereo)
        check("44.1 kHz stereo valid length only", (959...961).contains(encoded?.frames ?? 0))
    }

    static func headphoneGain() throws {
        func render(_ level: ReplyGain, headset: Bool, amount: Float) -> (rms: Float, peak: Float, limited: Int, first: Float) {
            let buffer = HeadphoneBuffer()
            buffer.prepareForCall(speaker: !headset)
            buffer.setGain(level, headphones: headset)
            var energy: Float = 0, highest: Float = 0, first: Float = 0
            var result = [Float](repeating: 0, count: 1024)
            for block in 0..<26 {
                let data = (0..<1024).map { i -> Int16 in
                    let value = sin(Float(i) * 2 * .pi / 32) * amount
                    return Int16(value * 32767).littleEndian
                }
                let pcm = data.withUnsafeBytes { Data($0) }
                let stamp = 200 + Double(block) * 1024 / 48000
                _ = buffer.enqueue(pcm, now: stamp)
                let n = result.withUnsafeMutableBufferPointer { buffer.render($0.baseAddress!, frames: 1024, now: stamp) }
                if n == 1024 {
                    var sum: Float = 0
                    for x in result { highest = max(highest, abs(x)); sum += x * x }
                    if first == 0 { first = sqrt(sum / 1024) }
                    if block >= 18 { energy += sum }
                }
            }
            return (sqrt(energy / 8192), highest, buffer.levelInfo["limited_blocks"] as? Int ?? -1, first)
        }
        let base = render(.original, headset: true, amount: 0.015)
        let clear = render(.clear, headset: true, amount: 0.015)
        let strong = render(.stronger, headset: true, amount: 0.015)
        let loud = render(.stronger, headset: true, amount: 1)
        let builtIn = render(.stronger, headset: false, amount: 0.015)
        let mute = render(.stronger, headset: true, amount: 0)
        let db6 = 20 * log10(clear.rms / base.rms)
        let db12 = 20 * log10(strong.rms / base.rms)
        check("quiet headphone signal +6 dB", abs(db6 - 6) < 0.05)
        check("quiet headphone signal +12 dB", abs(db12 - 12) < 0.05)
        check("gradual rise", strong.first < base.rms * 1.4 && strong.first > base.rms)
        check("loud peak protection below 0.72", loud.peak < HeadphoneBuffer.peak && loud.peak > 0.55 && loud.limited == 26)
        check("no speaker boost", abs(base.rms - builtIn.rms) < 0.000001)
        check("headphone trim does not synthesize audio", mute.rms == 0 && mute.peak == 0)
        let safe = HeadphoneBuffer()
        safe.setGain(.stronger, headphones: true)
        safe.prepareForCall(speaker: true)
        check("new call starts at original level", safe.gain == .original)
        let report: [String: Any] = ["passed": failures.isEmpty, "physical_airpods": false, "scope": "synthetic PCM and reply renderer",
                                    "measured_clear_db": db6, "measured_strong_db": db12, "strong_peak_for_full_scale": loud.peak,
                                    "loud_blocks_limited": loud.limited, "original_speaker_rms": base.rms,
                                    "speaker_rms_when_boost_requested": builtIn.rms, "silent_headphone_peak": mute.peak]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/duplex-gain.json"), options: .atomic)
    }

    @MainActor static func main() throws {
        try addressAndApps()
        try negotiateAndStop()
        try selectionAndConsent()
        try healthReports()
        try levelsAndQueues()
        try impairedNetwork()
        inputs()
        try headphoneGain()
        monitor()
        let result: [String: Any] = ["passed": failures.isEmpty, "passed_count": successes.count,
                                     "checks": successes, "failed": failures]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/duplex-unit.json"), options: .atomic)
        print("Duplex checks", successes.count, "passed,", failures.count, "failed")
        if !failures.isEmpty { exit(1) }
    }
}
