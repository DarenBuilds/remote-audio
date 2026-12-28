import SwiftUI
import AVFoundation
import Network

final class PhoneMic: ObservableObject {
    @Published private(set) var pairing: Pairing?
    @Published private(set) var pairingBusy = false
    @Published private(set) var pairingFailure: PairingFailure?
    private let vault: PairingVault?
    @Published var status = "未连接"
    @Published var active = false
    @Published var meter: Float = 0
    @Published var muted = false
    @Published private(set) var sending = false
    @Published private(set) var wantsPlayback = true
    @Published private(set) var returnStatus = ""
    @Published private(set) var returnLevel: Float = 0
    @Published private(set) var receiving = false
    @Published private(set) var gain: ReplyGain = .original
    @Published private(set) var headphoneLabel: String?
    private var allowsCallState = false
    private var macAdvice: UInt8 = 0
    @Published private(set) var terminal: TerminalState?
    var displayStatus: String {
        guard active, sending, wantsPlayback, let terminal, terminal != .manual else { return status }
        return terminal.ready ? "通话中" : terminal.label
    }
    private var networkLimit: DispatchWorkItem?
    private var networkDeadline: Date?
    private var networkGeneration = 0
    private var profileKey: String?
    private let preferences: UserDefaults
    let playback = HeadphoneBuffer()
    private let media: CallAudio
    private var peerReady = false
    private var player: ReturnPlayer?
    private var sessionID = UUID()
    private var permissionPending = false
    private let validAddress: (Pairing) -> Bool
    private var wire: Wire?
    private var epoch = 0
    private var retry: DispatchWorkItem?
    private var retryCount = 0
    private var diagnostics: [String: Any] = [:]
    private var diagnosticTimer: Timer?
    private var initialReportNeeded = false
    private var diagnosticURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("diagnostics.json")
    }
    private let diagnosticsEnabled: Bool

    init(pairing: Pairing? = nil, audio: PhoneAudio = DeviceAudio(),
         diagnosticsEnabled: Bool = true, preferences: UserDefaults = .standard,
         vault: PairingVault? = nil, validAddress: @escaping (Pairing) -> Bool = { DuplexAddress.isTailnet($0.host) && $0.port == DuplexAddress.port }) {
        self.pairing = pairing
        self.vault = vault
        self.preferences = preferences
        self.media = CallAudio(device: audio, output: playback)
        self.diagnosticsEnabled = diagnosticsEnabled
        self.validAddress = validAddress
        media.onStop = { [weak self] code, reason in self?.stop(reason, cause: code) }
        media.onGateChanged = { [weak self] in
            guard let self, self.active else { return }
            self.refreshAudioGate()
            self.reportAudioState()
            self.writeDiagnostics()
        }
        media.onAudio = { [weak self] rms, packets, stamp in
            guard let self, self.active, self.sending, !self.muted else { return }
            self.meter = rms
            self.diagnostics["aac_packets"] = (self.diagnostics["aac_packets"] as? Int ?? 0) + packets.count
            for frame in packets { self.wire?.send(AudioKind.uplink, audioEnvelope(frame, uptime: stamp)) }
        }
        if pairing == nil, vault?.shouldResume("primary") == true { recoverPairing() }
        guard diagnosticsEnabled else { return }
        // Relaunching after a fault must not replace the last call's
        // evidence with "idle". A fresh installation still reports idle.
        initialReportNeeded = !FileManager.default.fileExists(atPath: diagnosticURL.path)
        diagnosticTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.active || self.initialReportNeeded else { return }
            self.writeDiagnostics()
        }
    }

    // Compact, current-call metadata only. Snapshots are taken before
    // resetConnection and device.stop destroy the state we need to diagnose.
    private func writeDiagnostics() {
        guard diagnosticsEnabled else { return }
        initialReportNeeded = false
        let stats = playback.snapshot
        diagnostics["build"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "test"
        diagnostics["status"] = status
        diagnostics["meter"] = meter
        diagnostics["time"] = Date().timeIntervalSince1970
        diagnostics["wire"] = wire?.snapshot
        diagnostics["sending"] = sending
        diagnostics["terminal"] = terminal.map { String(describing: $0) }
        diagnostics["peer_ready"] = peerReady
        diagnostics["return_decoded"] = player?.decoded ?? 0
        diagnostics["return_drops"] = player?.discarded ?? 0
        diagnostics["return_meter"] = returnLevel
        diagnostics["return_rendered"] = stats.rendered
        diagnostics["return_audible_renders"] = stats.audibleRenders
        diagnostics["return_overflows"] = stats.overflows
        diagnostics["return_queued"] = stats.queued
        diagnostics["return_underruns"] = stats.underruns
        diagnostics["playback_wanted"] = wantsPlayback
        diagnostics["headphone_level"] = playback.levelInfo
        diagnostics["system_paused"] = media.paused
        diagnostics["playback_route"] = active ? actualPlayback.label : "未启动"
        diagnostics["voice_processing"] = active && media.device.voiceProcessing
        diagnostics["echo_blocks"] = playback.reference.correctedBlocks
        if active { diagnostics["route"] = media.device.route.ports }
        diagnostics["audio"] = media.diagnostics
        try? JSONSerialization.data(withJSONObject: diagnostics, options: .sortedKeys).write(to: diagnosticURL, options: .atomic)
    }

    deinit {
        diagnosticTimer?.invalidate()
        networkLimit?.cancel()
        media.stop()
    }

    var independent: Bool { vault?.independent("primary") == true }
    var canResetSelection: Bool {
        independent || vault?.needsReselection("primary") == true || pairingFailure?.stage == .decode
    }
    var hasPendingPair: Bool { vault?.hasPending("primary") == true }
    var restoreTitle: String {
        if pairingBusy { return "正在核对配对…" }
        return independent ? "恢复独立配对" : "恢复原配对"
    }
    var canEditPairing: Bool { !active && !permissionPending && !pairingBusy }

    func mainButton() {
        if pairing == nil { recoverPairing() }
        else if active { stop() }
        else { start() }
    }

    func recoverPairing(original: Bool = false) {
        switchPairing(original ? .original : .current)
    }

    func dismissPending() {
        guard canEditPairing else { return }
        do { try vault?.dismissPending("primary") }
        catch { status = error.localizedDescription; return }
        pairingFailure = nil
        status = "已放弃验证，原配对未变"
    }

    func verifyNewPairing() {
        guard hasPendingPair else { return }
        switchPairing(.verify)
    }

    func pair(_ url: String, completion: @escaping (Bool) -> Void = { _ in }) {
        guard canEditPairing else { completion(false); return }
        pairingFailure = nil
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("remotemicduplex://"), let p = Pairing.parse(value),
              PairingVault.valid(p), validAddress(p) else {
            status = value.contains("://") ? "请用 Mac 上的 Remote Audio 私网配对码" : "请粘贴完整配对链接，不能只填 IP 地址"
            completion(false)
            return
        }
        if let paired = pairing, paired.host == p.host, paired.port == p.port,
           paired.acknowledgement == p.acknowledgement {
            acknowledge(paired)
            status = "已配对"
            completion(true)
            return
        }
        switchPairing(.create(p), completion: completion)
    }

    private func switchPairing(_ action: PairingVault.Action, completion: @escaping (Bool) -> Void = { _ in }) {
        guard canEditPairing, let vault else { completion(false); return }
        pairingBusy = true
        pairingFailure = nil
        status = "正在核对配对"
        vault.execute(action, account: "primary") { [weak self] result in
            guard let self else { return }
            self.pairingBusy = false
            switch result {
            case .success(let value):
                self.pairing = value
                if self.independent { self.acknowledge(value) }
                self.status = self.independent ? "独立配对已验证" : "已恢复原配对"
                completion(true)
            case .failure(let failure):
                self.pairingFailure = failure
                self.status = failure.localizedDescription
                completion(false)
            }
        }
    }

    private var acknowledgementKey: String {
        PhonePairingPresentation.ackDefaultsKey + (independent ? ".independent" : "")
    }
    var pairingKind: PhonePairingKind {
        PhonePairingPresentation.kind(pairing: pairing, acknowledgedKey: preferences.string(forKey: acknowledgementKey))
    }
    var canStart: Bool { !pairingBusy && PhonePairingPresentation.canStart(pairingKind) }
    func keepRestoredPairing() {
        guard let pairing, case .restored = pairingKind else { return }
        acknowledge(pairing)
        self.pairing = pairing
        status = "已配对"
    }
    func disablePairing() {
        guard canEditPairing, let vault else { return }
        do {
            try vault.deactivate("primary")
            pairing = nil
            pairingFailure = nil
            status = "已停用，可手动恢复"
        } catch { status = error.localizedDescription }
    }
    private func acknowledge(_ pairing: Pairing) {
        preferences.set(pairing.acknowledgement, forKey: acknowledgementKey)
    }
    private var actualPlayback: PlaybackMode {
        guard active, wantsPlayback, media.ready else { return .off }
        if player?.failed == true { return .failed }
        return media.mode
    }

    private func updateHeadphones() {
        let route = media.headphoneRoute
        let key = route?.gainPreference
        if let key, key != profileKey {
            gain = ReplyGain(rawValue: preferences.integer(forKey: key)) ?? .original
        } else if route == nil && !media.active {
            gain = .original
        }
        if route != nil { profileKey = key }
        headphoneLabel = wantsPlayback ? route?.outputLabel : nil
        playback.setGain(gain, headphones: route != nil && wantsPlayback)
    }

    func setGain(_ value: ReplyGain) {
        guard wantsPlayback, let route = media.headphoneRoute else { return }
        gain = value
        if let key = route.gainPreference { preferences.set(value.rawValue, forKey: key) }
        playback.setGain(value, headphones: true)
        writeDiagnostics()
    }

    func setPlayback(_ enabled: Bool) {
        wantsPlayback = enabled
        media.requirePlayback(enabled)
        reportAudioState()
        updateHeadphones()
        player?.setEnabled(enabled && media.ready && media.mode.permitsAudio)
        if !enabled { playback.flush() }
        refreshReturnStatus()
    }

    private func refreshAudioGate() {
        updateHeadphones()
        sending = active && peerReady && media.ready
        media.enableInput(sending && !muted)
        if !sending || muted { meter = 0 }
        if player?.failed != true { player?.setEnabled(actualPlayback.permitsAudio) }
        if media.paused { status = media.pauseLabel }
        else if !media.ready { status = media.repairs > 0 ? "恢复音频中" : "正在准备音频" }
        else if sending { status = "传送中" }
        else { status = retryCount == 0 ? "连接中" : "重新连接中" }
        refreshReturnStatus()
    }

    private func refreshReturnStatus() {
        let mode = actualPlayback
        receiving = (player?.stream ?? 0) != 0 && mode.permitsAudio
        if !active { returnStatus = "" }
        else if media.paused { returnStatus = "麦克风和播放已暂停，最长等待 45 秒" }
        else if !wantsPlayback { returnStatus = "仅传麦克风" }
        else if !media.ready { returnStatus = "正在检查麦克风和播放设备" }
        else if !mode.permitsAudio { returnStatus = "仅传麦克风。" + mode.instruction }
        else if !sending { returnStatus = "等待 Mac 连接" }
        else if player?.supported != true { returnStatus = "正在核对 Mac 连接" }
        else if let terminal, terminal != .manual {
            let route = headphoneLabel ?? mode.label
            switch terminal {
            case .routed: returnStatus = route + " · 等待 Mac 播放声音"
            case .played: returnStatus = route + " · 已播放 Mac 声音"
            case .waiting: returnStatus = route + " · 请说一句话"
            default: returnStatus = route
            }
        }
        else {
            let route = mode == .speaker ? "内置扬声器 · 回声消除已开" : (headphoneLabel ?? mode.label)
            let hint: String
            if receiving { hint = "正在播放 Mac 声音" }
            else {
                switch macAdvice {
                case 1: hint = "已启用一键通话，请说话"
                case 2: hint = "已接通，等待 Mac 播放声音"
                case 3: hint = "请检查 Mac 上的通话状态"
                case 4: hint = "Mac 只接收麦克风"
                default: hint = "请确认 Mac 已允许双向通话"
                }
            }
            returnStatus = route + "\n" + hint
        }
    }

    func start() {
        guard !active, !permissionPending, canStart, let pairing else { return }
        guard validAddress(pairing) else { status = "请重新扫描 Mac 上的 Remote Audio 配对码"; return }
        if case .restored = pairingKind { acknowledge(pairing) }
        sessionID = UUID()
        epoch += 1
        let generation = epoch
        permissionPending = true
        status = "准备连接"
        media.device.requestPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.epoch == generation else { return }
                self.permissionPending = false
                guard granted else { self.status = "请允许麦克风访问"; return }
                self.active = true
                self.retryCount = 0
                self.peerReady = false
                self.diagnostics = ["reconnect_count": 0, "aac_packets": 0]
                self.gain = .original
                self.profileKey = nil
                self.media.start()
                guard self.active, self.epoch == generation else { return }
                self.armNetworkLimit()
                self.connect(pairing, generation: generation)
                self.refreshAudioGate()
                self.writeDiagnostics()
            }
        }
    }

    private func connect(_ pairing: Pairing, generation: Int) {
        guard active, epoch == generation, let port = NWEndpoint.Port(rawValue: pairing.port) else { return }
        if let deadline = networkDeadline, Date() >= deadline {
            stop("连接超过 45 秒，请检查 Tailscale", cause: "network_expired")
            return
        }
        retry = nil
        sending = false
        allowsCallState = false
        macAdvice = 0
        terminal = nil
        do {
            let parameters = try micParameters(pairing)
            parameters.includePeerToPeer = false
            let wire = Wire(NWConnection(host: NWEndpoint.Host(pairing.host), port: port, using: parameters))
            self.wire = wire
            status = retryCount == 0 ? "连接中" : "重新连接中"
            let player = ReturnPlayer(output: playback, enabled: actualPlayback.permitsAudio) {
                [weak wire] kind, data in wire?.send(kind, data)
            }
            self.player = player
            player.onState = { [weak self] in self?.refreshReturnStatus() }
            player.onLevel = { [weak self] rms in self?.returnLevel = rms }
            refreshReturnStatus()
            wire.onReady = { [weak self, weak wire] in
                guard let self, let wire, self.active, self.epoch == generation, self.wire === wire else { return }
                do {
                    let hello = Hello(name: UIDevice.current.name, duplex: DuplexOffer(session: self.sessionID, feedbackVersion: 1, stateVersion: 1,
                        terminalVersion: 1, wantsDuplex: self.wantsPlayback))
                    wire.send(1, try JSONEncoder().encode(hello))
                    self.diagnostics["last_transport_ready_ms"] = self.media.elapsedMS
                    self.refreshAudioGate()
                } catch { self.stop(error.localizedDescription, cause: "hello_failed") }
            }
            wire.onHeartbeat = { [weak self, weak wire] in
                guard let self, let wire, self.active, self.epoch == generation, self.wire === wire else { return }
                // Network heartbeats maintain leases only. A local graph
                // change is handled independently, even while reconnecting.
                self.player?.heartbeat()
                self.reportAudioState()
            }
            wire.onFrame = { [weak self, weak wire] kind, payload in
                guard let self, let wire, self.active, self.epoch == generation, self.wire === wire else { return }
                switch kind {
                case 3:
                    let busy = payload == Data([1])
                    let failure = TerminalState(stopPacket: payload)
                    self.stop(failure?.label ?? (busy ? "另一台设备正在通话" : "Mac 已停止接收"),
                              cause: failure == nil ? (busy ? "busy" : "mac_stop") : "terminal_failed")
                case AudioKind.terminal:
                    guard let state = TerminalState(packet: payload), !state.failed else { return }
                    if self.terminal != state {
                        self.terminal = state
                        self.refreshReturnStatus()
                        self.reportAudioState()
                    }
                case AudioKind.callState:
                    if payload.count == 3, payload.prefix(2) == Data([1, 0]), let hint = payload.last, hint <= 4 {
                        self.allowsCallState = true
                        if self.macAdvice != hint {
                            self.macAdvice = hint
                            self.refreshReturnStatus()
                        }
                        self.reportAudioState()
                    }
                case 6:
                    guard payload.count == 1, let flag = payload.first, flag <= 1 else { return }
                    self.muted = flag == 1
                    if !self.peerReady { self.diagnostics["last_peer_ready_ms"] = self.media.elapsedMS }
                    if let deadline = self.networkDeadline, Date() >= deadline {
                        self.stop("连接超过 45 秒，请重新开始", cause: "network_expired")
                        return
                    }
                    self.cancelNetworkLimit()
                    self.peerReady = true
                    self.retryCount = 0
                    self.refreshAudioGate()
                case AudioKind.status: self.player?.receiveStatus(payload)
                case AudioKind.playbackReport:
                    let readiness: AudioReadiness? = !self.wantsPlayback ? nil :
                        (self.media.ready ? .ready : (self.media.repairs > 0 ? .repairing : .starting))
                    let mode = self.actualPlayback
                    let external = mode == .headphones
                    self.player?.respond(to: payload, mode: mode, voiceProcessing: self.media.device.voiceProcessing,
                                         readiness: readiness, repairs: self.media.repairs,
                                         outputKind: external ? self.media.device.route.outputType : nil,
                                         gainDB: external ? self.playback.gain.rawValue : nil)
                case AudioKind.downlink:
                    guard self.sending, self.actualPlayback.permitsAudio else { return }
                    self.player?.receiveAudio(payload)
                default: break // Do not play even an authenticated reflected mic frame.
                }
            }
            wire.onClose = { [weak self, weak wire] reason in
                guard let self, let wire, self.active, self.epoch == generation, self.wire === wire else { return }
                self.resetConnection()
                self.scheduleReconnect(pairing, generation: generation, reason: reason)
            }
            wire.start()
        } catch { stop(error.localizedDescription, cause: "network_configuration_failed") }
    }
    private func reportAudioState() {
        guard active, allowsCallState else { return }
        if terminal != nil { wire?.send(AudioKind.terminal, Data([1, 0, wantsPlayback ? 1 : 0])) }
        wire?.send(AudioKind.callState, Data([1, media.paused ? 1 : (media.ready ? 2 : 3)]))
    }

    private func cancelNetworkLimit() {
        networkGeneration &+= 1
        networkLimit?.cancel()
        networkLimit = nil
        networkDeadline = nil
    }

    private func armNetworkLimit() {
        guard networkLimit == nil else { return }
        networkGeneration &+= 1
        let token = networkGeneration
        networkDeadline = Date().addingTimeInterval(45)
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.networkGeneration == token, self.active, !self.peerReady else { return }
            self.stop("未连接到 Mac，请检查 Tailscale 后重试", cause: "network_expired")
        }
        networkLimit = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: item)
    }

    private func scheduleReconnect(_ pairing: Pairing, generation: Int, reason: String) {
        guard active, epoch == generation else { return }
        armNetworkLimit()
        retryCount += 1
        status = media.paused ? media.pauseLabel : "重新连接中"
        diagnostics["reconnect_count"] = (diagnostics["reconnect_count"] as? Int ?? 0) + 1
        diagnostics["last_disconnect"] = reason
        diagnostics["last_disconnect_ms"] = media.elapsedMS
        writeDiagnostics()
        let delay = min(8.0, pow(2.0, Double(min(retryCount - 1, 3))))
        let work = DispatchWorkItem { [weak self] in self?.connect(pairing, generation: generation) }
        retry?.cancel(); retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    #if DUPLEX_SCENARIO && targetEnvironment(simulator)
    func simulateNetworkLoss() { wire?.close("模拟网络中断") }
    #endif

    private func resetConnection() {
        wire = nil
        sending = false
        peerReady = false
        terminal = nil
        media.enableInput(false)
        player?.close()
        player = nil
        playback.flush()
        meter = 0
        returnLevel = 0
        muted = false
        refreshReturnStatus()
    }

    func stop(_ reason: String = "已停止", cause: String = "user_stop") {
        epoch += 1
        permissionPending = false
        let wasActive = active
        if wasActive {
            var state = media.snapshot(cause)
            state["sending"] = sending
            state["headphone_level"] = playback.levelInfo
            state["peer_ready"] = peerReady
            state["return_decoded"] = player?.decoded ?? 0
            state["return_rendered"] = playback.snapshot.rendered
            state["wire"] = wire?.snapshot
            state["reconnect_count"] = diagnostics["reconnect_count"]
            diagnostics["before_stop"] = state
            diagnostics["route"] = media.device.route.ports
            diagnostics["stop_cause"] = cause
        }
        active = false
        cancelNetworkLimit()
        retry?.cancel()
        retry = nil
        retryCount = 0
        let old = wire
        resetConnection()
        if cause == "mac_stop" || cause == "busy" || cause == "terminal_failed" { old?.remoteEnded(reason) }
        else { old?.finish() }
        if wasActive { media.stop() }
        headphoneLabel = nil
        profileKey = nil
        status = reason
        if wasActive { writeDiagnostics() }
    }
}

struct PhoneView: View {
    @ObservedObject var mic: PhoneMic
    @State private var showPairing = false
    @State private var pairingText = ""
    @State private var scanning = false
    @State private var pairingError: String?
    @State private var externalPairing: URL?
    @State private var confirmOriginal = false
    @State private var confirmDismiss = false
    private var mainTitle: String {
        if mic.pairing == nil { return mic.restoreTitle }
        return mic.active ? "停止通话" : (mic.wantsPlayback ? "开始通话" : "开始传声")
    }
    private var restored: Bool {
        if case .restored = mic.pairingKind { return true }
        return false
    }
    private var showsAddress: Bool { PhonePairingPresentation.showsAddress(mic.pairingKind) }
    private var pairedAddress: String {
        guard let pairing = mic.pairing else { return "" }
        #if DUPLEX_SCENARIO
        // Screenshots from the isolated loopback scenario never expose endpoints.
        if pairing.host == "127.0.0.1" { return "•••.•••.•••.•••" }
        #endif
        let host = pairing.host.contains(":") && !pairing.host.hasPrefix("[") ? "[\(pairing.host)]" : pairing.host
        return "\(host):\(pairing.port)"
    }
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Text(MicAppearance.name).font(.system(size: 20, weight: .semibold)).tracking(-0.6)
                            .lineLimit(1).minimumScaleFactor(0.85).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 8)
                        Button { pairingError = nil; showPairing = true } label: { Image(systemName: "qrcode") }
                            .buttonStyle(MicIconButtonStyle()).accessibilityLabel("配对")
                            .accessibilityIdentifier("pairing").disabled(!mic.canEditPairing)
                            .padding(-4) // Keep the original 36 pt artwork, with a 44 pt hit region.
                    }
                    MicStatusLabel(
                        status: mic.displayStatus,
                        phase: mic.pairingFailure != nil ? .error : MicLinkPhase.from(status: mic.status, active: mic.active, sending: mic.sending),
                        level: mic.meter,
                        muted: mic.muted
                    ).padding(.top, 65)
                    Text(mic.pairing == nil ? "连接你的 Mac" : PhonePairingPresentation.title(mic.pairingKind))
                        .font(.system(size: 28, weight: .semibold)).tracking(-0.6)
                        .padding(.top, 12).lineLimit(2)
                        .accessibilityLabel(mic.pairing == nil ? "连接你的 Mac" : PhonePairingPresentation.title(mic.pairingKind))
                    if showsAddress {
                        // Use existing inter-row whitespace for the selectable address.
                        Text(pairedAddress).font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(MicAppearance.muted).padding(.top, 8)
                            .frame(minHeight: 44, alignment: .topLeading)
                            .contentShape(Rectangle()).textSelection(.enabled)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Mac 地址：\(pairedAddress)").accessibilityIdentifier("paired-address")
                    }
                    if restored {
                        HStack(spacing: 12) {
                            Button("继续使用") { mic.keepRestoredPairing() }
                                .buttonStyle(.borderedProminent).tint(MicAppearance.ink).foregroundStyle(.black)
                            Button("停用") { mic.disablePairing(); showPairing = true }
                                .buttonStyle(.bordered)
                        }
                        Text("请确认是你的 Mac 再继续。也可停用此配对，保留原记录。")
                            .font(.caption).foregroundStyle(MicAppearance.muted)
                            .padding(.top, 8)
                    }
                    MicWaveform(level: mic.meter, active: mic.active && !mic.muted)
                        .padding(.top, showsAddress ? (restored ? 27 : 13) : 32).padding(.bottom, 32)
                    Button { mic.mainButton() } label: {
                        Image(systemName: mic.pairing == nil ? "key" : (mic.active ? "stop.fill" : "mic"))
                            .font(.system(size: 34, weight: .medium)).foregroundStyle(.black)
                            .frame(width: 100, height: 100)
                            .background(MicAppearance.ink, in: Circle())
                            .contentShape(Circle())
                    }.buttonStyle(.plain).disabled(mic.pairing == nil ? !mic.canEditPairing : !mic.canStart)
                        .accessibilityLabel(mainTitle)
                        .accessibilityHint(mic.pairing == nil ? "点按可恢复配对，首次使用请点右上角配对。" :
                            (mic.active ? "结束远程通话并让 Mac 恢复本机声音。" : "开始使用这台设备的麦克风。"))
                        .accessibilityIdentifier("record")
                        .frame(maxWidth: .infinity)
                    Text(mainTitle).font(.system(size: 16))
                        .foregroundStyle(MicAppearance.muted).padding(.top, 20).frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle(isOn: Binding(get: { mic.wantsPlayback }, set: mic.setPlayback)) {
                            Label("双向通话", systemImage: "speaker.wave.2")
                                .font(.headline)
                        }
                        .accessibilityIdentifier("listen")
                        .accessibilityHint("关闭后仅传麦克风。")
                        Text("关闭后仅传麦克风。")
                            .font(.subheadline).foregroundStyle(MicAppearance.muted)
                        if mic.headphoneLabel != nil {
                            Text("耳机播放音量").font(.subheadline.weight(.semibold))
                            Picker("耳机播放音量", selection: Binding(get: { mic.gain }, set: mic.setGain)) {
                                ForEach(ReplyGain.allCases, id: \.rawValue) { Text($0.label).tag($0) }
                            }.pickerStyle(.segmented).accessibilityIdentifier("reply-gain")
                            Text("先调低耳机音量，再逐档调高。仅影响 Mac 传来的声音。")
                                .font(.caption).foregroundStyle(MicAppearance.muted)
                        }
                        if !mic.returnStatus.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                if mic.receiving {
                                    Image(systemName: mic.returnLevel > 0.0001 ? "speaker.wave.2.fill" : "speaker")
                                        .foregroundStyle(mic.returnLevel > 0.0001 ? MicAppearance.accent : MicAppearance.muted)
                                }
                                Text(mic.returnStatus)
                                    .font(.subheadline).foregroundStyle(MicAppearance.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.padding(16).frame(maxWidth: 460)
                        .background(MicAppearance.surface, in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity).padding(.top, 24)
                    Spacer(minLength: 20)
                    Label("加密连接", systemImage: "lock")
                        .font(.system(size: 13)).foregroundStyle(MicAppearance.muted)
                        .frame(maxWidth: .infinity)
                }.padding(30).frame(minHeight: geometry.size.height, alignment: .top)
            }.scrollIndicators(.hidden)
        }.background(MicAppearance.canvas.ignoresSafeArea()).foregroundStyle(MicAppearance.ink)
            .tint(MicAppearance.accent).preferredColorScheme(.dark)
            .onOpenURL { url in if mic.canEditPairing { externalPairing = url } }
            .confirmationDialog("仅连接你自己的 Mac", isPresented: Binding(
                get: { externalPairing != nil }, set: { if !$0 { externalPairing = nil } }
            ), presenting: externalPairing) { url in
                Button("确认配对") { mic.pair(url.absoluteString) }
                Button("取消", role: .cancel) {}
            } message: { url in
                Text("请核对 Mac 的地址 " + (Pairing.parse(url.absoluteString)?.host ?? "无效"))
            }
            .sheet(isPresented: $showPairing) {
                NavigationStack {
                    Form {
                        switch mic.pairingKind {
                        case .paired(let name):
                            Section("当前配对") {
                                LabeledContent("Mac", value: name)
                                LabeledContent("地址") { Text(pairedAddress).textSelection(.enabled) }
                                Button("停用此配对，保留记录") { mic.disablePairing() }
                            }
                        case .restored(let name):
                            Section("上次配对（需确认）") {
                                LabeledContent("Mac", value: name)
                                LabeledContent("地址") { Text(pairedAddress).textSelection(.enabled) }
                                Button("继续使用此配对") { mic.keepRestoredPairing() }
                                Button("停用此配对，保留记录") { mic.disablePairing() }
                            }
                        case .unpaired:
                            Section {
                                Button(mic.restoreTitle) { pairingError = nil; mic.recoverPairing() }
                                Text("首次配对请扫描自己 Mac 上的 Remote Audio 配对码。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if mic.canResetSelection {
                            Button("切回原配对") { confirmOriginal = true }
                                .alert("切回原配对？", isPresented: $confirmOriginal) {
                                    Button("取消", role: .cancel) {}
                                    Button("恢复原配对") { pairingError = nil; mic.recoverPairing(original: true) }
                                } message: { Text("请确认 Mac 也在使用原配对。两份记录均保留在本机。") }
                        }
                        if mic.hasPendingPair {
                            Button("重试验证新配对") { pairingError = nil; mic.verifyNewPairing() }
                            Button("放弃重试") { confirmDismiss = true }
                                .alert("放弃这次验证？", isPresented: $confirmDismiss) {
                                    Button("取消", role: .cancel) {}
                                    Button("放弃重试") { pairingError = nil; mic.dismissPending() }
                                } message: { Text("现用配对不变，不删除钥匙串记录。") }
                        }
                        Button { scanning = true } label: { Label("扫描二维码", systemImage: "qrcode.viewfinder") }
                            .disabled(mic.hasPendingPair)
                        SecureField("粘贴完整配对链接", text: $pairingText).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("配对") { applyPairing(pairingText) }.disabled(mic.hasPendingPair)
                        if let error = pairingError ?? mic.pairingFailure?.localizedDescription {
                            Text(error).foregroundStyle(.red)
                        }
                        if mic.pairingBusy { ProgressView("正在核对配对") }
                        Section("关于") { LabeledContent(MicAppearance.name, value: MicAppearance.version) }
                    }.disabled(!mic.canEditPairing)
                        .navigationTitle("连接 Mac").toolbar { Button("完成") { showPairing = false } }
                }.tint(MicAppearance.accent).preferredColorScheme(.dark)
                .onDisappear { pairingText = "" }
                .fullScreenCover(isPresented: $scanning) {
                    PairScanner { value in
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard Pairing.parse(trimmed) != nil, trimmed.hasPrefix("remotemicduplex://") else {
                            // Let PairScanner show a generic QR error; also seed the paste-panel hint.
                            if !trimmed.contains("://") {
                                pairingError = "请扫描 Mac 上的配对二维码，或粘贴完整配对链接（不能只填 IP）"
                            } else {
                                pairingError = "请扫描 Mac 上的 Remote Audio 配对码"
                            }
                            return false
                        }
                        scanning = false
                        applyPairing(trimmed)
                        return true
                    }
                }
            }
    }
    private func applyPairing(_ value: String) {
        pairingText = ""
        pairingError = nil
        mic.pair(value) { accepted in
            if accepted { showPairing = false }
            else { pairingError = mic.status }
        }
    }
}

#if !DUPLEX_SCENARIO
@main struct RemoteMicPhone: App {
    @StateObject var mic = PhoneMic(vault: PairingVault())
    var body: some Scene { WindowGroup { PhoneView(mic: mic) } }
}

#endif
