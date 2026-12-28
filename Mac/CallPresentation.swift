import Foundation

/// The Mac can wait for its paired device or stop the active call.
/// It cannot turn on a remote microphone. Starting a call on the iPad
/// is always an explicit action there.
struct CallPresentation {
    enum Action { case pair, authorize, start, stop, restore, none }
    let title: String
    let detail: String
    let action: Action
    let warning: Bool
    let inCall: Bool

    init(_ title: String, _ detail: String, _ action: Action = .none, warning: Bool = false, inCall: Bool = false) {
        self.title = title
        self.detail = detail
        self.action = action
        self.warning = warning
        self.inCall = inCall
    }

    var button: String? {
        switch action {
        case .pair: return "恢复配对"
        case .authorize, .start: return "开始通话"
        case .stop: return "停止通话"
        case .restore: return "恢复本机"
        case .none: return nil
        }
    }

    static func current(_ receiver: Receiver, _ call: OneTouch, _ inputs: InputSwitch) -> Self {
        let peer = receiver.slot.label
        let audio = receiver.assistant
        if receiver.pairingBusy { return Self("正在恢复配对", "请留意 Mac 的系统提示。") }
        if receiver.connected {
            if receiver.systemPaused || (call.managesTerminal && call.terminal == .paused) {
                return Self("通话暂时中断", "正在等待 " + peer + " 恢复。", .stop)
            }
            if !receiver.terminalRequested {
                if call.ownsInput {
                    return Self("通话中", "只使用 " + peer + " 的麦克风，声音留在 Mac。", .stop, inCall: true)
                }
                return Self("正在连接", "正在准备 " + peer + " 的麦克风。", .stop)
            }
            if call.managesTerminal && call.terminal.ready && call.ownsInput && audio.localPlaybackSuppressed {
                return Self("通话中", "使用 " + peer + " 听和说。", .stop, inCall: true)
            }
            if call.terminal == .waiting {
                return Self("正在连接", "请对 " + peer + " 说句话。", .stop)
            }
            if call.terminal == .checkingInput {
                return Self("正在连接", "正在确认声音已切换到 " + peer + "。", .stop)
            }
            return Self("正在连接", "如果 Mac 提示录制系统音频，请确认是否允许。", .stop)
        }
        if call.ownsInput || call.pending || audio.playbackReleased == nil && audio.releasing {
            return Self("正在恢复本机", "请稍候。")
        }
        if inputs.current == .remote && !inputs.canSelectRemote {
            return Self("请恢复本机", "远端已断开。点下方按钮，改用 Mac 内置麦克风。", .restore, warning: true)
        }
        if audio.playbackReleased == false {
            return Self("请检查本机声音", "如果 Mac 仍无声，请重开 Remote Audio。", warning: true)
        }
        if receiver.pairing == nil {
            if receiver.pairingFailure != nil {
                return Self("配对未恢复", "请在 Mac 允许访问原配对，或点右上角查看配对选项。", .pair, warning: true)
            }
            return Self("连接 " + peer, "已有配对可以直接恢复。首次使用请点右上角配对。", .pair)
        }
        if inputs.inputs.device(.remote) == nil {
            return Self("通话组件不可用", "请检查声音组件是否已经安装。", warning: true)
        }
        if inputs.inputs.selected?.restorable != true {
            return Self("请检查 Mac 麦克风", "请先确认本机能正常收音。", warning: true)
        }
        if !call.enabled || call.pendingOriginChange {
            return Self("使用 " + peer + " 通话", call.pendingOriginChange ?
                "本机麦克风有变动，请重新确认。" : "Mac 的声音和通知会在 " + peer + " 播放。", .authorize)
        }
        guard call.listening, receiver.active else {
            if call.listening {
                return Self("正在重新连接", "请检查 Mac 上的 Tailscale 是否在线。", .start, warning: true)
            }
            return Self("通话已暂停", "点击开始后，就能在 " + peer + " 上通话。", .start)
        }
        if let reason = receiver.callFailure {
            let detail: String
            switch reason {
            case .outputFailure:
                if let failed = audio.failure, failed.contains("回声") { detail = failed }
                else if let failed = audio.failure, failed.contains("播放设备") || failed.contains("提示音") { detail = failed }
                else { detail = "请允许 Remote Audio 录制系统音频，再从 " + peer + " 重试。" }
            case .inputConflict: detail = "有应用仍在用本机麦克风。请让它跟随系统设置，再重试。"
            case .manualChange: detail = "本机声音设置已改变。已保留你的选择，请重新通话。"
            case .noInput: detail = "没听到 " + peer + " 的声音，请重新开始通话。"
            default: detail = "未能切换麦克风，请检查本机声音后重试。"
            }
            return Self("通话未接通", detail, warning: true)
        }
        if receiver.status == "连接超时" || receiver.status == "连接中断" || receiver.status == "已断开" {
            return Self("连接已断开", "声音已回到 Mac。请在 " + peer + " 上重新开始通话。")
        }
        return Self("已就绪", "在 " + peer + " 上点「开始通话」。")
    }

    /// Re-read state on every click. A stale control cannot end a later
    /// session, approve a different pair or switch a microphone.
    @discardableResult
    static func perform(_ expected: Action, receiver: Receiver, call: OneTouch, inputs: InputSwitch,
                        session: UUID?) -> OneTouch.SystemConsent? {
        guard receiver.callID == session, current(receiver, call, inputs).action == expected else { return nil }
        switch expected {
        case .pair: receiver.recoverPairing()
        case .authorize: return call.prepareSystemConsent()
        case .start: call.listen(true)
        case .stop: call.endCurrentCall()
        case .restore:
            inputs.refresh()
            if !receiver.connected && !call.ownsInput && inputs.current == .remote { inputs.select(.local) }
        case .none: break
        }
        return nil
    }
}
