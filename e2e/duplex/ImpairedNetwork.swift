import AVFoundation

extension DuplexTests {
    // Reproducible datagram impairment after authentication. The real Wire
    // rejects a sequence older than the most recently accepted datagram.
    // Here the clocks are independent, and the actual AAC decoder, control
    // state and playout ring run against a deterministic delivery schedule.
    static func impairedNetwork() throws {
        try exerciseLink(dropPackets: false)
        try exerciseLink(dropPackets: true)
    }

    private static func exerciseLink(dropPackets: Bool) throws {
        struct Event {
            let due: Int
            let sequence: Int
            let kind: UInt8
            let data: Data
        }
        // Virtual time. Each tick represents a single 1024-sample AAC packet.
        let ticks = 2813
        let packetMS = 1024.0 / 48.0
        let blackout = 1360..<1384
        var recoveredAt: Int?
        var drained = true
        var countAfterGap = 0
        var now = 100.0
        var tick = -1
        var sequence = 0
        var delivered = 0
        var muted = false
        var announcementsToLose = dropPackets ? 2 : 0
        var events: [Event] = []
        var requests: [Data] = []
        var lost = 0
        var reordered = 0
        var firstAudio: Int?
        var silentWhenOff = true
        var peakQueue = 0
        var saved: Data?
        let output = HeadphoneBuffer()
        let player = ReturnPlayer(output: output, enabled: true, clock: { now + 30 }) { kind, data in
            if kind == AudioKind.listen { requests.append(data) }
        }
        let sender = ReturnSender(offer: DuplexOffer(session: UUID()), clock: { now }) { kind, data in
            sequence += 1
            if kind == AudioKind.status && tick >= 0 && announcementsToLose > 0 {
                announcementsToLose -= 1
                return
            }
            if kind == AudioKind.downlink {
                if saved == nil { saved = data }
                if dropPackets && (blackout.contains(tick) || tick.isMultiple(of: 17)) { lost += 1; return }
            }
            // Baseline one-way delay of two packets and up to four more
            // packets of jitter. Attach no meaning to this as a real 5G trace.
            let delay = tick < 0 ? 0 : 2 + (dropPackets && tick.isMultiple(of: 19) ? 4 : (tick.isMultiple(of: 4) ? 1 : 0))
            events.append(Event(due: tick + delay, sequence: sequence, kind: kind, data: data))
        }!
        func deliver() {
            let due = events.filter { $0.due <= tick }
            events.removeAll { $0.due <= tick }
            for event in due {
                if event.sequence <= delivered { reordered += 1; continue }
                delivered = event.sequence
                if event.kind == AudioKind.status { player.receiveStatus(event.data) }
                else { player.receiveAudio(event.data) }
            }
        }
        sender.heartbeat()
        deliver()
        sender.receiveListen(requests.removeFirst())
        deliver()
        let encoder = try AACEncoder()
        var stream: UInt32 = 0
        let rendered = TestSignal.block(0, offset: 0, frames: 1024)
        var meter = SignalMeter()
        for i in 0..<ticks {
            tick = i
            now = 100 + Double(i * 1024) / 48000
            if i == 0 { stream = sender.beginStream()! }
            if i > 0 && i.isMultiple(of: 47) {
                player.heartbeat()
                if !requests.isEmpty { sender.receiveListen(requests.removeLast()) }
                sender.heartbeat()
            }
            if dropPackets && i == 65 {
                player.setEnabled(false)
                requests.removeAll()  // drop the disarm message, leave audio in flight
                muted = true
            }
            if dropPackets && i == 84 {
                player.setEnabled(true)
                sender.receiveListen(requests.removeLast())
                stream = sender.beginStream()!
                muted = false
            }
            let source = TestSignal.block(TestSignal.assistant, offset: i * 1024, frames: 1024)
            if let batch = try encoder.encode(source) {
                for frame in batch.packets { sender.transmit(frame, stamp: now, stream: stream) }
            }
            deliver()
            if dropPackets, i == 110, let saved {
                let count = player.decoded
                player.receiveAudio(saved)
                check("old reply cannot play on a new stream after losses", count == player.decoded && player.stream == stream)
            }
            peakQueue = max(peakQueue, output.snapshot.queued)
            let n = output.render(rendered.floatChannelData![0], frames: 1024, now: now + 30)
            if muted && (n != 0 || output.snapshot.queued != 0 || player.stream != 0) { silentWhenOff = false }
            if dropPackets, (blackout.upperBound - 6..<blackout.upperBound).contains(i) && (n != 0 || output.snapshot.queued > 0) { drained = false }
            let previous = meter.detected
            meter.add(rendered)
            if meter.detected > previous && firstAudio == nil { firstAudio = i }
            if dropPackets, i >= blackout.upperBound && meter.detected > previous {
                if recoveredAt == nil { recoveredAt = i }
                countAfterGap += 1
            }
        }
        let stats = output.snapshot
        let recovery = (recoveredAt ?? ticks) - blackout.upperBound
        if dropPackets {
            check("two lost start announcements recover before next heartbeat", announcementsToLose == 0 && (firstAudio ?? 100) < 16)
            check("lost stop request still silences local output immediately", silentWhenOff)
            check("bounded AAC playout recovers with jitter, drops and reordering",
                  lost > 160 && reordered > 80 && peakQueue <= HeadphoneBuffer.capacity && meter.replyOnly &&
                  meter.detected > 2100 && player.decoded > 2100 && player.stream == stream && stream == 2)
            check("half-second loss drains stale samples before recovery", drained)
            check("audible AAC recovers after a half-second gap", recovery >= 2 && recovery < 12 && countAfterGap > 1100)
        } else {
            check("one minute of moderate jitter has continuous AAC playout",
                  lost == 0 && reordered == 0 && stats.underruns == 0 && stats.overflows == 0 &&
                  meter.replyOnly && meter.detected > 2800 && player.decoded > 2800 && player.stream == 1)
            check("moderate jitter does not build a backlog", (firstAudio ?? 100) < 12 && peakQueue <= 5 * 1024)
        }
        sender.close()
        player.close()
        check(dropPackets ? "impaired downlink ends with no pending playout" : "baseline output stops and drains", output.snapshot.queued == 0 && player.stream == 0)
        var report: [String: Any] = [
            "passed": failures.isEmpty,
            "method": "deterministic post-authentication AAC downlink only, simulated clocks, no hardware",
            "seconds": Double(ticks) * packetMS / 1000,
            "one_way_min_ms": 2 * packetMS, "one_way_max_ms": (dropPackets ? 6 : 3) * packetMS,
            "intentionally_lost_audio": lost, "old_sequence_drops": reordered,
            "lost_start_status": (dropPackets ? 2 : 0) - announcementsToLose, "first_audio_ms": Double(firstAudio ?? -1) * packetMS,
            "peak_queue_ms": Double(peakQueue) / 48, "underruns": stats.underruns, "overflows": stats.overflows,
            "decoded_packets": player.decoded, "audible_output_blocks": meter.detected,
            "real_mobile_network": false
        ]
        if dropPackets {
            report["outage_ms"] = Double(blackout.count) * packetMS
            report["resume_after_outage_ms"] = Double(recovery) * packetMS
            report["drained_during_outage"] = drained
            report["silent_when_off"] = silentWhenOff
        }
        let name = dropPackets ? "duplex-impaired" : "duplex-jitter"
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: "artifacts/\(name).json"), options: .atomic)
    }
}
