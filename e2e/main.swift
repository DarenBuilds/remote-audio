import Foundation
import Network

let outputPath = CommandLine.arguments.dropFirst().first ?? "artifacts/transport.json"
let p = try Pairing.fresh(host: "127.0.0.1", name: "E2E")
let parameters = try micParameters(p)
parameters.includePeerToPeer = false
parameters.requiredInterfaceType = .loopback
parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 48149)
let listener = try NWListener(using: parameters)
var server: Wire?
var client: Wire?
var bad: Wire?
var results: [String: Any] = ["kind": "real DTLS datagrams with synthetic PCM", "positive": false, "wrong_key_rejected": false]
var serverSessions = 0
var acceptedPayloads = 0
var stopPackets = 0
var startedNegative = false
var expected = Data()
for n in 0..<960 {
    var sample = Int16(sin(Double(n) * 2 * .pi * 440 / 48000) * 12000).littleEndian
    expected.append(withUnsafeBytes(of: &sample) { Data($0) })
}
var finished = false
func finish(_ ok: Bool) {
    guard !finished else { return }; finished = true
    results["server_ready_sessions"] = serverSessions
    results["server_accepted_payloads"] = acceptedPayloads
    results["encrypted_stops_received"] = stopPackets
    results["passed"] = ok
    try? FileManager.default.createDirectory(at: URL(fileURLWithPath: outputPath).deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: outputPath))
    print(ok ? "transport E2E PASS" : "transport E2E FAIL")
    exit(ok ? 0 : 1)
}
listener.newConnectionHandler = { connection in
    let w = Wire(connection); server = w
    w.diagnostic = { print("server", $0) }
    w.onReady = {
        serverSessions += 1
        if serverSessions > 1 { finish(false) }
    }
    w.onFrame = { kind, payload in
        if kind == 3 {
            // Simulate losing the first two application STOP frames. Do not
            // close here: the test must observe a third unique datagram.
            stopPackets += 1
            return
        }
        if kind == 2 {
            acceptedPayloads += 1
            guard acceptedPayloads == 1 else { finish(false); return }
            results["positive"] = payload == expected
            results["pcm_bytes"] = payload.count
            w.send(2, payload)
        }
    }
    w.start()
}
listener.stateUpdateHandler = { state in
    print("listener", state)
    guard case .ready = state else { return }
    let w = Wire(NWConnection(host: "127.0.0.1", port: 48149, using: try! micParameters(p))); client = w
    w.diagnostic = { print("client", $0) }
    w.onReady = { w.send(2, expected) }
    w.onFrame = { kind, payload in
        guard kind == 2 && payload == expected else { finish(false); return }
        guard !startedNegative else { finish(false); return }
        startedNegative = true
        w.finish()
        w.send(2, expected) // No media is allowed after an explicit finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard stopPackets == 3 else { finish(false); return }
            let badPair = try! Pairing.fresh(host: "127.0.0.1", name: "wrong")
            let b = Wire(NWConnection(host: "127.0.0.1", port: 48149, using: try! micParameters(badPair))); bad = b
            b.onReady = { results["wrong_key_rejected"] = false; finish(false) }
            b.onClose = { _ in
                results["wrong_key_rejected"] = true
                finish(results["positive"] as? Bool == true && serverSessions == 1 && acceptedPayloads == 1)
            }
            b.start()
        }
    }
    w.onClose = { _ in }
    w.start()
}
listener.start(queue: .main)
DispatchQueue.main.asyncAfter(deadline: .now() + 55) { results["timeout"] = true; finish(false) }
dispatchMain()
