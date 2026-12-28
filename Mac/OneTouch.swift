import Foundation
import Combine
import CoreAudio

// Each slot has its own Keychain record. Only the selected slot can listen;
// additionally admit only one authenticated live call within that slot.
enum PairSlot: String, CaseIterable {
    case tablet = "primary", phone = "phone-v1"
    var label: String { self == .tablet ? "iPad" : "iPhone" }
    static let preference = "voicebridge.active-slot"
    static func selected(_ defaults: UserDefaults) -> PairSlot {
        PairSlot(rawValue: defaults.string(forKey: preference) ?? "") ?? .tablet
    }
}

struct CallApproval: Codable, Equatable {
    let pairing: String
    let origin: String
    let assistant: String?
    let slot: String

    func matches(pair: Pairing?, selection: AssistantApp?, slot: PairSlot) -> Bool {
        guard pairing == pair?.acknowledgement, self.slot == slot.rawValue else { return false }
        return assistant == selection?.rawValue
    }
}

// All transitions run on main. No audio is inspected or stored here.
// Use a separate, short-lived owner for the automatic default-input change.
final class OneTouch: ObservableObject {
    private enum Phase { case idle, preparing, switching, owned, restoring }
    @Published private(set) var enabled = false
    @Published private(set) var message = "首次开启需确认原麦克风和助手"
    @Published private(set) var listening = false
    private var approval: CallApproval?
    private let receiver: Receiver
    private let inputs: InputSwitch
    private let hardware: InputHardware
    private let protector: InputGuard
    private let defaults: UserDefaults
    private let now: () -> Double
    private var timer: Timer?
    private var phase: Phase = .idle
    private var since = 0.0
    private var origin: InputDevice?
    private var session: UUID?
    private var manualOverride = false
    private var suppressReturn = false
    private var lostAt: Double?
    private var suspendedAt: Double?
    private var generation = 0
    private var nextListener = 0.0
    private var sleeping = false
    private var stopWhenSwitched = false
    private var unreadableSince: Double?
    private var lastAutoCheck = 0.0
    // One bounded, in-memory exception for a HAL device disappearing while
    // the call unwinds. Never change the intermediate user's selected device.
    private var displaced: (via: InputDevice, original: InputDevice, until: Double)?
    // An old per-app grant is never sufficient to share other apps or
    // notifications. Retain it for a rollback without consulting it here.
    let systemWide: Bool
    private var approvalKey: String {
        (systemWide ? "voicebridge.systemCall.v1." : "voicebridge.oneTouch.") + receiver.slot.rawValue
    }
    var pendingOriginChange: Bool {
        enabled && phase == .idle && !receiver.connected && inputs.inputs.selected?.fingerprint != approval?.origin
    }
    func prepareSystemConsent() -> SystemConsent? {
        inputs.refresh()
        guard systemWide, !receiver.connected, !receiver.pairingBusy, phase == .idle,
              let pair = receiver.pairing, let original = inputs.inputs.selected, original.restorable,
              inputs.inputs.device(.remote) != nil, receiver.assistant.selected == .wholeMac else { return nil }
        return SystemConsent(origin: original.fingerprint, pair: pair.acknowledgement, slot: receiver.slot,
                             text: consentText)
    }
    struct SystemConsent: Identifiable {
        let id = UUID()
        let origin: String
        let pair: String
        let slot: PairSlot
        let text: String
    }
    func confirmSystem(_ item: SystemConsent) {
        guard systemWide, receiver.slot == item.slot, !receiver.connected else { return }
        enable(confirmedOrigin: item.origin, confirmedApp: .wholeMac, confirmedPair: item.pair)
    }
    // Stop only the current peer. A new, explicit start on the iPad may
    // reuse an existing authorization without another Mac action.
    func endCurrentCall() {
        guard receiver.connected else { return }
        receiver.stopCall()
    }
    private var listenKey: String { approvalKey + ".listen" }
    var ownsInput: Bool { phase == .owned || phase == .restoring }
    var pending: Bool { phase == .switching || phase == .preparing }
    // A DTLS connection and a default device are insufficient evidence.
    // Acquire the mic only after the private reply reader has started. Grant
    // "routed" only after the selected application's active input is known.
    // Never toggle another process's audio settings to force a route.
    @Published private(set) var terminal: TerminalState = .waiting {
        didSet { if oldValue != terminal { receiver.publishTerminal() } }
    }
    private(set) var observedInput: AssistantInputRoute = .unknown
    private let inspectInput: (AssistantApp, AudioDeviceID, AudioDeviceID?) -> AssistantInputRoute
    private var sinceIntent = 0.0
    private var incorrectSince: Double?
    private var preparingSince: Double?
    private var lastInspection = -Double.infinity
    private var verifyRestoration: (until: Double, app: AssistantApp, remote: AudioDeviceID, original: AudioDeviceID)?
    var managesTerminal: Bool {
        enabled && listening && receiver.terminalRequested && session != nil && approval?.assistant != nil
    }

    func intentChanged() {
        sinceIntent = now()
        incorrectSince = nil
        preparingSince = nil
        observedInput = .unknown
        terminal = .waiting
        if !receiver.terminalRequested && receiver.terminalSupported {
            receiver.assistant.pauseAutomatic()
            if systemWide { suppressReturn = false }
        }
    }

    private func terminateTerminal(_ reason: TerminalState) {
        guard managesTerminal && receiver.connected else { return }
        receiver.endTerminal(reason)
        if phase == .idle && !manualOverride { message = reason.label }
    }

    private func pollTerminal(_ stamp: Double) {
        let assistant = receiver.assistant
        guard let app = assistant.selected else { return }
        if !assistant.available || (systemWide && !assistant.systemReady) {
            assistant.pauseAutomatic()
            if phase == .preparing || phase == .switching || phase == .owned { restore() }
            terminal = .preparing
            if preparingSince == nil { preparingSince = stamp }
            if stamp - (preparingSince ?? stamp) > 6 { terminateTerminal(.outputFailure) }
            return
        }
        // The listen lease, not the status packet, authorizes a tap.
        guard !suppressReturn else { terminateTerminal(.outputFailure); return }
        if assistant.canStart {
            if systemWide {
                guard app == .wholeMac, let session, permitted, receiver.terminalSupported,
                      receiver.terminalRequested else { terminateTerminal(.outputFailure); return }
                assistant.startSystem(session)
            } else { assistant.start(automatic: true) }
        }
        guard assistant.localPlaybackSuppressed else {
            terminal = .preparing
            if preparingSince == nil { preparingSince = stamp }
            if stamp - (preparingSince ?? stamp) > 45 { terminateTerminal(.outputFailure) }
            return
        }
        preparingSince = nil
        if phase == .idle { acquire() }
        guard phase == .owned, let origin, hardware.read().selected?.id == receiver.selected else {
            terminal = .checkingInput
            return
        }
        if stamp - lastInspection >= 0.4 {
            lastInspection = stamp
            observedInput = inspectInput(app, receiver.selected, origin.id)
        }
        switch observedInput {
        case .remote:
            incorrectSince = nil
            terminal = assistant.replyConfirmed ? .played : .routed
        case .idle:
            incorrectSince = nil
            // Playback is independent of a voice client. A confirmed
            // default route with no active reader is a valid system call.
            terminal = systemWide ? (assistant.replyConfirmed ? .played : .routed) : .awaitingAssistant
        case .original, .other, .unknown:
            terminal = .checkingInput
            if incorrectSince == nil { incorrectSince = stamp }
            if stamp - (incorrectSince ?? stamp) >= 3 {
                terminateTerminal(observedInput == .unknown ? .inputFailure : .inputConflict)
            }
        }
    }

    private func checkRestoration(_ stamp: Double) {
        guard let check = verifyRestoration else { return }
        guard stamp <= check.until, session == nil || !receiver.connected || lostAt != nil else {
            verifyRestoration = nil
            return
        }
        guard stamp - lastInspection >= 0.4 else { return }
        lastInspection = stamp
        observedInput = inspectInput(check.app, check.remote, check.original)
        guard phase == .idle, hardware.read().selected?.id == check.original else { return }
        if observedInput == .original || (systemWide && observedInput == .idle) {
            verifyRestoration = nil
            message = systemWide ? "已恢复 Mac 通话" : "已恢复原麦克风，助手正在使用"
        } else if observedInput == .remote && check.until - stamp < 2 {
            message = systemWide ? "请重新打开仍未恢复声音的应用。" : "本机输入已恢复，助手仍占用远端输入"
        }
    }

    var advice: UInt8 {
        if managesTerminal { return terminal.ready ? 2 : 1 }
        if receiver.assistant.armed { return 2 }
        guard enabled, listening, session != nil else { return 0 }
        if manualOverride || suppressReturn { return 3 }
        if receiver.assistant.selected == nil { return 4 }
        return 1
    }
    var replyText: String {
        let assistant = receiver.assistant
        if managesTerminal { return terminal.label }
        guard enabled && listening, !assistant.armed else { return assistant.status }
        guard assistant.selected != nil else { return "仅使用远程麦克风" }
        if !receiver.connected { return receiver.slot.label + " 开始通话并传声后自动回传" }
        if receiver.systemPaused { return "已暂停回传，等待原设备恢复" }
        // Preserve specific user stops, tap failures and permission errors.
        if manualOverride || suppressReturn { return assistant.status }
        if assistant.available && session != nil { return "收到麦克风声音后自动回传" }
        return assistant.status
    }
    var consentText: String {
        if systemWide {
            let peer = receiver.slot.label
            return "以后这台已配对的 " + peer + " 开始双向通话时，Mac 的所有应用声音和通知都将只在 " +
                peer + " 播放，使用默认麦克风的应用会听到 " + peer + " 的声音。通知可能包含私人信息。\n\n" +
                "停止通话或断开后恢复本机。Remote Audio 不保存录音。你随时可以在 Mac 上停止通话或撤销允许。"
        }
        let name = inputs.name
        let app = receiver.assistant.selected?.rawValue ?? "不回传"
        return "仅在这台已配对的" + receiver.slot.label + "开始通话并传来声音后，将“" +
            name + "”切换为 BlackHole 2ch。停止、长时间暂停或断线时恢复“" + name +
            "”。本机应用可能随即重新收到本机声音。\n\n助手范围为“" + app +
            "”。只有对端允许播放时才回传。自动通话期间，所选助手仅在对端播放，停止后恢复本机播放。关闭窗口后仍在菜单栏待命。"
    }

    init(receiver: Receiver, inputs: InputSwitch, hardware: InputHardware,
         protector: InputGuard, defaults: UserDefaults, systemWide: Bool = true, automatic: Bool = true,
         inspectInput: @escaping (AssistantApp, AudioDeviceID, AudioDeviceID?) -> AssistantInputRoute = AssistantInputRoute.inspect,
         now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.systemWide = systemWide
        self.inspectInput = inspectInput
        self.receiver = receiver
        self.inputs = inputs
        self.hardware = hardware
        self.protector = protector
        self.defaults = defaults
        self.now = now
        receiver.oneTouch = self
        inputs.onInputChanged = { [weak self] snapshot in self?.observed(snapshot) }
        inputs.onManualSelection = { [weak self] in
            self?.displaced = nil
            self?.override()
        }
        configureSlot()
        receiver.assistant.onSelection = { [weak self] _ in
            guard let self, self.enabled else { return }
            self.disable("助手已改变，请重新确认一键通话")
        }
        receiver.assistant.onReturnCancelled = { [weak self] in self?.suppressReturn = true }
        if automatic {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            tick()
        }
    }

    private func configureSlot() {
        displaced = nil
        approval = nil
        enabled = false
        listening = false
        if let data = defaults.data(forKey: approvalKey),
           let stored = try? JSONDecoder().decode(CallApproval.self, from: data),
           stored.pairing == receiver.pairing?.acknowledgement, stored.slot == receiver.slot.rawValue,
           (systemWide ? stored.assistant == AssistantApp.wholeMac.rawValue :
            (stored.assistant == nil || AssistantApp.allCases.contains(where: { $0 != .wholeMac && $0.rawValue == stored.assistant }))) {
            receiver.assistant.choose(stored.assistant.flatMap(AssistantApp.init(rawValue:)))
            approval = stored
            enabled = true
            listening = defaults.bool(forKey: listenKey)
            message = listening ? "已授权，等待通话" : "已停止接收，点开始接收恢复待命"
        } else {
            receiver.assistant.choose(systemWide ? .wholeMac : .chatGPT)
            message = systemWide ? "首次通话需要你在 Mac 确认" : "首次开启需确认原麦克风和助手"
        }
    }

    func changedSlot() {
        guard !receiver.active, !receiver.connected, phase == .idle else { return }
        defaults.set(receiver.slot.rawValue, forKey: PairSlot.preference)
        configureSlot()
        nextListener = 0
        tick()
    }

    func enable(confirmedOrigin: String, confirmedApp: AssistantApp?, confirmedPair: String) {
        inputs.refresh()
        guard let original = inputs.inputs.selected, original.restorable, original.fingerprint == confirmedOrigin,
              inputs.inputs.device(.remote) != nil else {
            message = "先选择可恢复的本机麦克风，并确认已安装 BlackHole 2ch"
            return
        }
        guard (confirmedApp == .wholeMac) == systemWide, !systemWide || !receiver.connected,
              !receiver.pairingBusy, phase == .idle, let pair = receiver.pairing, pair.acknowledgement == confirmedPair,
              confirmedApp == receiver.assistant.selected else {
            message = "配对或助手已改变，请重新确认"
            return
        }
        let value = CallApproval(pairing: pair.acknowledgement, origin: original.fingerprint,
                                 assistant: confirmedApp?.rawValue, slot: receiver.slot.rawValue)
        guard let data = try? JSONEncoder().encode(value) else { return }
        approval = value
        defaults.set(data, forKey: approvalKey)
        enabled = true
        manualOverride = false
        suppressReturn = false
        listen(true)
        if receiver.connected { accepted(receiver.callID) }
        tick()
    }

    func disable(_ reason: String = "一键通话已关闭") {
        enabled = false
        approval = nil
        defaults.removeObject(forKey: approvalKey)
        defaults.removeObject(forKey: listenKey)
        listening = false
        if systemWide { receiver.stop() }
        finish()
        message = reason
    }

    func listen(_ value: Bool) {
        if systemWide && value && !enabled { return }
        listening = value && enabled
        if enabled { defaults.set(value, forKey: listenKey) }
        if value {
            nextListener = now() + 5
            if !receiver.active { receiver.start() }
            if enabled { message = "已授权，等待通话" }
        } else {
            receiver.stop()
            if enabled { message = "已停止接收，点开始接收恢复待命" }
        }
    }

    func sleep() {
        sleeping = true
        receiver.stop()
        finish()
    }

    func wake() {
        sleeping = false
        nextListener = now() + 1
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        sleeping = true
        receiver.stop()
        finish()
        // Core Audio may publish the selected device asynchronously. Allow
        // a pending restoration to settle while the normal app exits.
        for _ in 0..<12 where phase == .restoring || phase == .switching {
            observed(hardware.read())
            if phase != .idle { Thread.sleep(forTimeInterval: 0.03) }
        }
    }

    func accepted(_ id: UUID?) {
        guard let id, enabled, listening else { return }
        if session != id {
            finish()
            manualOverride = false
            suppressReturn = false
            session = id
        }
        verifyRestoration = nil
        displaced = nil
        lastInspection = -.infinity
        intentChanged()
        if let suspendedAt, now() - suspendedAt >= 45 { manualOverride = true }
        lostAt = nil
        guard !manualOverride else { return }
        let selected = hardware.read().selected
        if phase == .idle && (selected?.fingerprint != approval?.origin || selected?.restorable != true) {
            override()
            message = "当前输入与授权设备不同，已保留当前输入"
            return
        }
        message = "已连接，等待有效麦克风声音"
    }

    func lost(explicit: Bool) {
        guard session != nil else { return }
        if explicit {
            finish()
        } else {
            pause()
            // A closed authenticated transport is a confirmed loss. Do not
            // wait out the packet-loss grace period a second time.
            if managesTerminal { restore() }
        }
    }

    func pause() {
        guard session != nil else { return }
        if managesTerminal {
            terminal = .paused
            observedInput = .unknown
            incorrectSince = nil
            preparingSince = nil
            lastInspection = -.infinity
        }
        receiver.assistant.pauseAutomatic()
        if lostAt == nil { lostAt = now() }
        if suspendedAt == nil { suspendedAt = now() }
        if pending { restore() }
        if !manualOverride { message = "声音暂停，等待原通话恢复" }
    }

    private func finish() {
        if managesTerminal, let app = receiver.assistant.selected, let origin {
            verifyRestoration = (now() + 6, app, receiver.selected, origin.id)
            lastInspection = -.infinity
        }
        receiver.assistant.pauseAutomatic()
        restore()
        session = nil
        lostAt = nil
        suspendedAt = nil
        if enabled && phase == .idle && !manualOverride { message = "已结束，等待下次通话" }
    }

    private func override() {
        guard session != nil || phase != .idle else { return }
        manualOverride = true
        suppressReturn = true
        receiver.assistant.pauseAutomatic()
        relinquish()
        message = "已保留手动选择，本次不再自动切换"
    }

    private func relinquish() {
        generation &+= 1
        phase = .idle
        stopWhenSwitched = false
        unreadableSince = nil
        origin = nil
        protector.disarm()
    }

    private func displacedBy(_ device: InputDevice) {
        if managesTerminal, let origin, device.restorable, device.fingerprint != origin.fingerprint {
            displaced = (device, origin, now() + 2.5)
        }
        override()
    }

    private func observed(_ state: InputSnapshot) {
        guard let current = state.selected else { return }
        if phase == .idle, let handoff = displaced {
            if current.fingerprint == handoff.via.fingerprint && now() <= handoff.until { return }
            displaced = nil
            // macOS can reselect the virtual mic when an intervening physical
            // input vanishes. Only unwind a just-owned BlackHole, once, and
            // only to the same authorized origin. A second choice wins.
            if enabled, listening, !sleeping, now() <= handoff.until, current.role == .remote,
               current.id == receiver.selected, approval?.origin == handoff.original.fingerprint,
               !state.devices.contains(where: { $0.fingerprint == handoff.via.fingerprint }),
               state.devices.contains(where: { $0.restorable && $0.fingerprint == handoff.original.fingerprint }) {
                origin = handoff.original
                phase = .owned
                restore()
                return
            }
        }
        switch phase {
        case .idle:
            if session != nil && !manualOverride && current.fingerprint != approval?.origin { override() }
        case .preparing:
            if current.fingerprint != origin?.fingerprint { override() }
        case .switching:
            if current.role == .remote {
                phase = .owned
                if stopWhenSwitched { restore() }
                else { message = "已切到远程麦克风" }
            } else if current.fingerprint != origin?.fingerprint { override() }
        case .owned:
            if current.role != .remote { displacedBy(current) }
        case .restoring:
            if current.fingerprint == origin?.fingerprint {
                relinquish()
                message = "原麦克风已恢复"
            } else if current.role != .remote { override() }
        }
    }

    private func restore() {
        switch phase {
        case .idle, .restoring: return
        case .preparing: relinquish(); return
        case .switching:
            stopWhenSwitched = true
            observed(hardware.read())
            return
        case .owned: break
        }
        let state = hardware.read()
        guard let current = state.selected else {
            // HAL can briefly report zero/default or an empty list during
            // device changes. Hold the lease briefly without guessing a
            // destination. Never make a delayed write after this window.
            if unreadableSince == nil {
                unreadableSince = now()
                message = "正在确认原麦克风"
            }
            return
        }
        unreadableSince = nil
        guard current.role == .remote else { displacedBy(current); return }
        guard let target = state.devices.first(where: { $0.restorable && $0.fingerprint == origin?.fingerprint }) else {
            manualOverride = true
            message = "原麦克风不可用，请手动选择输入"
            relinquish()
            return
        }
        if managesTerminal, let app = receiver.assistant.selected {
            verifyRestoration = (now() + 6, app, current.id, target.id)
            lastInspection = -.infinity
        }
        phase = .restoring
        since = now()
        do {
            try hardware.transition(from: current, to: target)
            inputs.refresh()
            observed(hardware.read())
        } catch {
            if hardware.read().selected?.role != .remote { override(); return }
            message = "未能恢复，请点恢复本机"
            manualOverride = true
        }
    }

    private var permitted: Bool {
        guard enabled, listening, !sleeping, !manualOverride, let session,
              receiver.connected, receiver.callID == session, !receiver.systemPaused,
              approval?.matches(pair: receiver.pairing, selection: receiver.assistant.selected, slot: receiver.slot) == true
        else { return false }
        return true
    }

    private func acquire() {
        guard phase == .idle, permitted, receiver.hasLiveAudio else { return }
        let state = hardware.read()
        guard let original = state.selected, original.restorable, original.fingerprint == approval?.origin,
              let remote = state.device(.remote), remote.id == receiver.selected else {
            override()
            message = "输入与授权不符，已保留当前设备"
            return
        }
        generation &+= 1
        let current = generation
        since = now()
        origin = original
        phase = .preparing
        do {
            try protector.prepare(for: original) { [weak self] ready in
                guard let self, current == self.generation, self.phase == .preparing else { return }
                guard ready && self.protector.alive else { self.fail(); return }
                guard self.permitted && self.receiver.hasLiveAudio else { self.relinquish(); return }
                if self.systemWide && self.receiver.terminalRequested {
                    guard self.receiver.assistant.localPlaybackSuppressed, self.receiver.assistant.systemReady,
                          !self.suppressReturn else { self.relinquish(); return }
                }
                self.phase = .switching
                self.since = self.now()
                do {
                    try self.hardware.transition(from: original, to: remote)
                    self.inputs.refresh()
                    self.observed(self.hardware.read())
                } catch { self.fail() }
            }
        } catch { fail() }
    }

    private func fail() {
        manualOverride = true
        receiver.assistant.pauseAutomatic()
        if phase == .switching && hardware.read().selected?.role == .remote { phase = .owned; restore() }
        else { relinquish() }
        message = "自动切换未完成，请检查输入或使用菜单栏"
    }

    func tick() {
        let stamp = now()
        checkRestoration(stamp)
        if let handoff = displaced, stamp > handoff.until { displaced = nil }
        if stamp - lastAutoCheck >= 0.50 || phase == .switching || phase == .restoring {
            lastAutoCheck = stamp
            if session != nil || phase != .idle || displaced != nil { observed(hardware.read()) }
        }
        if pending && stamp - since > 3 { fail() }
        if phase == .restoring && stamp - since > 2 {
            manualOverride = true
            message = "原麦克风未恢复，请手动选择"
            relinquish()
        }
        if let unreadableSince {
            if stamp - unreadableSince > 2 {
                manualOverride = true
                message = "无法确认当前麦克风，请检查输入"
                relinquish()
            } else {
                restore()
                if self.unreadableSince != nil { return }
            }
        }
        if phase == .owned && !protector.alive {
            manualOverride = true
            receiver.assistant.pauseAutomatic()
            restore()
            message = "恢复保护已退出，已停止自动切换"
        }
        if phase == .owned && session == nil { restore() }
        guard enabled && listening && !sleeping else { return }
        if !receiver.active && stamp >= nextListener {
            nextListener = stamp + 10
            receiver.start()
        }
        if managesTerminal && (manualOverride || suppressReturn) {
            terminateTerminal(manualOverride ? .manualChange : .outputFailure)
            return
        }
        guard session != nil && !manualOverride else { return }
        // Do not unmute a local microphone behind a user's explicit mute.
        if receiver.connected && receiver.muted && !receiver.systemPaused { return }
        if receiver.hasLiveAudio && permitted {
            if let suspendedAt, stamp - suspendedAt >= 45 {
                manualOverride = true
                restore()
                message = "已超时，请重新开始通话"
                return
            }
            let resumed = lostAt != nil
            lostAt = nil
            suspendedAt = nil
            if resumed && phase == .owned { message = "通话已恢复，正在使用远程麦克风" }
            if managesTerminal {
                pollTerminal(stamp)
                return
            }
            if phase == .idle { acquire() }
            if !systemWide && phase == .owned && !suppressReturn && (!receiver.terminalSupported || receiver.terminalRequested) &&
                receiver.assistant.canStart && receiver.assistant.available &&
                hardware.read().selected?.role == .remote {
                receiver.assistant.start(automatic: true)
            }
        } else if phase != .idle || lostAt != nil || receiver.assistant.automatic {
            if lostAt == nil { pause() }
            if let lostAt, stamp - lostAt >= 2 { restore() }
            if let suspendedAt, stamp - suspendedAt >= 45 {
                manualOverride = true
                message = "远程声音已超时，等待新通话"
            }
        } else if managesTerminal && receiver.connected && !receiver.systemPaused {
            terminal = .waiting
            if stamp - sinceIntent > 30 { terminateTerminal(.noInput) }
        }
    }
}
