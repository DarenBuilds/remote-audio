import Foundation
import Network
import Security
import CryptoKit

struct Pairing: Codable {
    var host: String
    var port: UInt16 = 48139
    var key: String
    var name: String = "Mac"
    var secret: Data? {
        guard key.count == 64 else { return nil }
        var bytes = Data()
        var index = key.startIndex
        while index < key.endIndex {
            let end = key.index(index, offsetBy: 2)
            guard let byte = UInt8(key[index..<end], radix: 16) else { return nil }
            bytes.append(byte); index = end
        }
        return bytes
    }
    // Keep the PSK out of UserDefaults. The UI only needs an install-local acknowledgement.
    var acknowledgement: String { Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString() }
    static func fresh(host: String, name: String) throws -> Pairing {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw MicError.message("无法生成配对密钥")
        }
        return Pairing(host: host, key: bytes.map { String(format: "%02x", $0) }.joined(), name: name)
    }
    /// Payload for QR / paste links. Prefer the query form: system Camera and
    /// some URL openers drop the fragment, which used to make a valid QR look
    /// like a bare address after scanning.
    private var payloadBase64: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    var url: URL? { link(scheme: "remotemic") }
    var duplexURL: URL? { link(scheme: "remotemicduplex") }
    // A build 10/11 scanner only accepts host "pair". It must refuse a new
    // recovery QR, since those versions would overwrite the original item.
    var independentURL: URL? { link(scheme: "remotemicduplex", host: "pair-v2") }
    private func link(scheme: String, host route: String = "pair") -> URL? {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let b64 = payloadBase64 else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = route
        components.queryItems = [URLQueryItem(name: "p", value: b64)]
        return components.url
    }
    /// Legacy fragment links (`remotemic://pair#…`) remain readable so older
    /// Mac builds and already-copied paste strings still pair.
    static func parse(_ text: String) -> Pairing? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 4096, let url = URL(string: trimmed),
              (url.scheme == "remotemic" && url.host == "pair") ||
              (url.scheme == "remotemicduplex" && (url.host == "pair" || url.host == "pair-v2")) else { return nil }
        let b64Source: String?
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            b64Source = items.first(where: { $0.name == "p" })?.value
        } else {
            b64Source = nil
        }
        guard var b64 = b64Source ?? url.fragment, !b64.isEmpty else { return nil }
        b64 = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64), let p = try? JSONDecoder().decode(Pairing.self, from: data), p.secret != nil, !p.host.isEmpty, p.port > 1024 else { return nil }
        return p
    }
}

enum MicError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}

enum PairStore {
    // Never open the official application's Keychain item, even in a local build.
    static let namespace = "org.example.remoteaudio"
    static let service = namespace + ".pairing"
}

func micParameters(_ pairing: Pairing) throws -> NWParameters {
    guard let key = pairing.secret else { throw MicError.message("配对信息无效") }
    let tls = NWProtocolTLS.Options()
    let identity = Data("remote-mic-v1".utf8)
    let keyDispatch = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let idDispatch = identity.withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, keyDispatch as __DispatchData, idDispatch as __DispatchData)
    // Require a fresh PSK handshake even when reconnecting to the same
    // address. A cached session must never outlive a pairing change.
    sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
    sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
    sec_protocol_options_set_tls_false_start_enabled(tls.securityProtocolOptions, false)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .DTLSv12)
    sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .DTLSv12)
    guard let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) else {
        throw MicError.message("系统不支持配对加密套件")
    }
    sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, suite)
    let params = NWParameters(dtls: tls, udp: NWProtocolUDP.Options())
    params.serviceClass = .interactiveVoice
    params.includePeerToPeer = false
    return params
}

enum AudioKind {
    static let uplink: UInt8 = 2
    static let status: UInt8 = 8
    static let listen: UInt8 = 9
    static let downlink: UInt8 = 10
    static let playbackReport: UInt8 = 11
    static let callState: UInt8 = 12
    static let terminal: UInt8 = 13
}

// Sent only inside the authenticated session and only on explicit version
// agreement. Reports never constitute permission to capture or play audio.
enum TerminalState: UInt8 {
    case manual = 0, waiting, preparing, awaitingAssistant, routed, played, checkingInput, paused
    case inputConflict = 16, outputFailure, noInput, inputFailure, manualChange

    var failed: Bool { rawValue >= 16 }
    var ready: Bool { self == .routed || self == .played }

    var label: String {
        switch self {
        case .manual: return "未自动接管"
        case .waiting: return "请对远端设备说话"
        case .preparing: return "正在接通双向通话"
        case .awaitingAssistant: return "请打开助手语音"
        case .routed: return "远端收音已确认，等待回复"
        case .played: return "远端已收音并播放回复"
        case .checkingInput: return "正在核对助手收音"
        case .paused: return "通话暂时中断，正在恢复"
        case .inputConflict: return "助手仍在使用其他麦克风，通话未接通"
        case .outputFailure: return "未能接通回复，通话已停止"
        case .noInput: return "未收到有效声音，通话已停止"
        case .inputFailure: return "未能确认助手收音，通话已停止"
        case .manualChange: return "本机音频已改动，自动通话已停止"
        }
    }

    var packet: Data { Data([1, rawValue]) }
    init?(packet: Data) {
        guard packet.count == 2, packet.first == 1, let code = packet.last else { return nil }
        self.init(rawValue: code)
    }
    var stopPacket: Data { failed ? Data([2, rawValue]) : Data() }
    init?(stopPacket: Data) {
        guard stopPacket.count == 2, stopPacket.first == 2, let code = stopPacket.last,
              let state = TerminalState(rawValue: code), state.failed else { return nil }
        self = state
    }
}

// An optional v4 extension. Old decoders ignore it. No new frames are sent to
// an old phone, and a new phone waits for positive confirmation from the Mac.
struct DuplexOffer: Codable, Equatable {
    var version: UInt8 = 1
    let session: UUID
    var feedbackVersion: UInt8? = nil
    var stateVersion: UInt8? = nil
    var terminalVersion: UInt8? = nil
    var wantsDuplex: Bool? = nil
}

struct Hello: Codable {
    var version = 4
    var sentUptime = ProcessInfo.processInfo.systemUptime
    var sampleRate = 48000
    var channels = 1
    var format = "aac-lc"
    var name: String
    var duplex: DuplexOffer? = nil
}

// All methods and callbacks belong to the main queue. Audio callbacks copy data
// before dispatching here. Payloads are never logged.
final class Wire {
    let connection: NWConnection
    var onReady: (() -> Void)?
    var onHeartbeat: (() -> Void)?
    var onFrame: ((UInt8, Data) -> Void)?
    var onClose: ((String) -> Void)?
    var diagnostic: ((String) -> Void)?
    private var sendSequence: UInt64 = 0
    private var receivedSequence: UInt64 = 0
    private var pendingHello: Data?
    private var receivedHello: Data?
    private var muteState: Data?
    private var pendingBytes = 0
    private var pendingAudio = 0
    private var finishing = false
    private var heartbeatCount = 0
    private var closed = false
    private var established = false
    private var timer: DispatchSourceTimer?
    private var lastReceived = ProcessInfo.processInfo.systemUptime
    private(set) var droppedFrames = 0
    var snapshot: [String: Any] { ["tx_sequence":sendSequence,"rx_sequence":receivedSequence,"pending_bytes":pendingBytes,"rx_age":ProcessInfo.processInfo.systemUptime - lastReceived,"audio_drops":droppedFrames,"established":established] }

    init(_ connection: NWConnection) { self.connection = connection }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            self.diagnostic?(String(describing: state))
            switch state {
            case .ready:
                guard !self.established else { return }
                self.established = true; self.lastReceived = ProcessInfo.processInfo.systemUptime; self.onReady?(); self.receive()
            case .failed: self.close("连接失败，请检查配对和网络")
            case .cancelled: self.close("已断开")
            default: break
            }
        }
        connection.start(queue: .main)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            if ProcessInfo.processInfo.systemUptime - self.lastReceived > (self.established ? 9 : 15) { self.close("连接超时"); return }
            if self.connection.state == .ready {
                self.onHeartbeat?()
                self.heartbeatCount += 1
                guard self.heartbeatCount.isMultiple(of: 2) else { return }
                if let hello = self.pendingHello { self.send(1, hello) }
                if let mute = self.muteState { self.send(6, mute) }
                self.send(4, Data())
            }
        }
        self.timer = timer; timer.resume()
    }
    func send(_ kind: UInt8, _ payload: Data) {
        guard !closed, !finishing || kind == 3, payload.count <= 4096 else { return }
        if kind == 1 { pendingHello = payload }
        if kind == 6 { muteState = payload }
        let audio = kind == AudioKind.uplink || kind == AudioKind.downlink
        if audio {
            guard pendingBytes <= 2048, pendingAudio < 8 else { droppedFrames += 1; return }
            pendingAudio += 1
        } else if pendingBytes > 8192 && kind != 3 { return }
        sendSequence += 1
        var sequence = sendSequence.bigEndian
        var frame = Data([kind])
        frame.append(withUnsafeBytes(of: &sequence) { Data($0) }); frame.append(payload)
        let size = frame.count; pendingBytes += size
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes = max(0, self.pendingBytes - size)
            if audio { self.pendingAudio -= 1 }
            if error != nil { self.close("连接中断") }
        })
    }
    // Give the encrypted stop datagram a chance to leave before cancelling.
    // Detach callbacks synchronously so an earlier session can never restart.
    func finish(busy: Bool = false, failure: TerminalState? = nil, listenerSide: Bool = false) {
        guard !closed, !finishing else { return }
        onClose = nil; onReady = nil; onHeartbeat = nil; onFrame = nil
        guard established else { close(); return }
        finishing = true
        timer?.cancel()
        // DTLS datagrams can be lost. Stop local audio immediately and repeat
        // only the idempotent STOP on this same connection, never the payload.
        let reason = busy ? Data([1]) : (failure?.stopPacket ?? Data())
        send(3, reason)
        for delay in [0.05, 0.12] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.send(3, reason) }
        }
        // The listener must outlive the remote close_notify and duplicate
        // STOPs. Cancelling the UDP tuple at the phone's 200 ms deadline
        // would reinterpret its last datagrams as fresh handshake attempts.
        let drain = (listenerSide || busy || failure != nil) ? 0.80 : 0.20
        DispatchQueue.main.asyncAfter(deadline: .now() + drain) { self.close() }
    }
    // STOP is deliberately repeated on DTLS. Closing a UDP flow after the
    // first datagram prematurely can make the listener allocate new handshake
    // slots for its delayed copies. Release the application synchronously but
    // drain this *same* authenticated tuple briefly, never echo or replay it.
    func remoteEnded(_ reason: String, listenerSide: Bool = false) {
        guard !closed, !finishing else { return }
        finishing = true
        timer?.cancel()
        let notify = onClose
        onClose = nil; onReady = nil; onHeartbeat = nil; onFrame = nil
        notify?(reason)
        DispatchQueue.main.asyncAfter(deadline: .now() + (listenerSide ? 0.65 : 0.2)) { self.close() }
    }

    func close(_ reason: String = "已停止") {
        guard !closed else { return }; closed = true
        timer?.cancel(); timer = nil; pendingHello = nil; muteState = nil; connection.cancel()
        onClose?(reason)
    }
    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.closed, !self.finishing else { return }
            if let data, data.count >= 9, data.count <= 4105 {
                let kind = data[0]
                let sequence = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt64.self).bigEndian }
                if sequence > self.receivedSequence {
                    self.receivedSequence = sequence; self.lastReceived = ProcessInfo.processInfo.systemUptime
                    let payload = Data(data.dropFirst(9))
                    if kind == 4 { self.send(5, Data()) }
                    else if kind == 7 { self.pendingHello = nil }
                    else if kind == 1 {
                        self.send(7, Data())
                        if let hello = self.receivedHello {
                            if hello != payload { self.close("音频协议不匹配"); return }
                        } else {
                            self.receivedHello = payload; self.onFrame?(kind, payload)
                        }
                    } else if kind != 5 { self.onFrame?(kind, payload) }
                }
            }
            if self.closed { return }
            if error != nil { self.close("已断开"); return }
            self.receive()
        }
    }
}


/// How the phone UI should present a loaded pairing.
/// UserDefaults ack is wiped on uninstall; Keychain pairing often survives — treat
/// that as "上次配对" until the user keeps it or pairs again in this install.
enum PhonePairingKind: Equatable {
    case unpaired
    case restored(name: String)
    case paired(name: String)
}

enum PhonePairingPresentation {
    static let unpairedTitle = "未配对 · 扫码连接 Mac"
    static let ackDefaultsKey = "RemoteMic.pairingAcknowledgedKey"

    static func displayName(for pairing: Pairing) -> String {
        let name = pairing.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Mac" : name
    }

    static func kind(pairing: Pairing?, acknowledgedKey: String?) -> PhonePairingKind {
        guard let pairing else { return .unpaired }
        let host = pairing.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return .unpaired }
        let name = displayName(for: pairing)
        if let acknowledgedKey, acknowledgedKey == pairing.acknowledgement { return .paired(name: name) }
        return .restored(name: name)
    }

    static func title(_ kind: PhonePairingKind) -> String {
        switch kind {
        case .unpaired: return unpairedTitle
        case .restored(let name): return "上次配对：\(name)"
        case .paired(let name): return name
        }
    }

    static func showsAddress(_ kind: PhonePairingKind) -> Bool {
        if case .unpaired = kind { return false }
        return true
    }

    /// Restored (Keychain left after uninstall / upgrade before ack exists) can
    /// still start — blocking start made 0.1.1→0.1.2 upgrades look "unable to
    /// connect". Banner + 忘记 remain; starting auto-acks in PhoneMic.start.
    static func canStart(_ kind: PhonePairingKind) -> Bool {
        switch kind {
        case .paired, .restored: return true
        case .unpaired: return false
        }
    }
}
