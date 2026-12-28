import AppKit
import SwiftUI

@MainActor
final class InputMenuController: NSObject {
    private let item: NSStatusItem?
    private let model: InputSwitch
    private weak var receiver: Receiver?
    private weak var call: OneTouch?
    private let showWindow: () -> Void
    var showSettings: (() -> Void)?
    private var timer: Timer?
    private var ticks = 0
    private var lastWarning = false

    init(model: InputSwitch, receiver: Receiver? = nil, call: OneTouch? = nil,
         install: Bool = true, showWindow: @escaping () -> Void) {
        self.model = model
        self.receiver = receiver
        self.call = call
        self.showWindow = showWindow
        item = install ? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) : nil
        super.init()
        guard let item, let button = item.button else { return }
        item.autosaveName = "org.example.remoteaudio.input"
        item.behavior = []
        item.isVisible = true
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(pressed)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        update()
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func update() {
        ticks += 1
        if ticks.isMultiple(of: 10) { model.refresh() }
        else { model.tick() }
        guard let button = item?.button else { return }
        if let receiver, let call {
            let state = CallPresentation.current(receiver, call, model)
            let title = state.inCall ? receiver.slot.label : (receiver.connected ? "连接中" : (state.warning ? "请检查" : "本机"))
            if title != button.title || button.image == nil {
                button.image = NSImage(systemSymbolName: state.warning ? "exclamationmark.circle" :
                    (state.inCall ? "waveform" : "mic.fill"), accessibilityDescription: "Remote Audio")
                button.title = title
            }
            button.toolTip = state.title + " · " + state.detail
            button.setAccessibilityLabel("Remote Audio · " + state.title)
            return
        }
        let warning = model.recoveryNeeded || model.error != nil
        if button.title != model.title || button.image == nil || warning != lastWarning {
            lastWarning = warning
            button.image = NSImage(systemSymbolName: warning ? "mic.slash.fill" : "mic.fill",
                                   accessibilityDescription: "默认麦克风")
            button.title = model.title
        }
        let action = model.current == .remote ? "点按恢复本机麦克风" : "切换前请确认 iPad 已开始传送"
        let detail = "默认输入 \(model.name)\niPad \(model.remote.label)\n\(action) · 右键查看更多"
        button.toolTip = model.error ?? detail
        button.setAccessibilityLabel(detail)
    }

    @objc private func pressed() {
        model.refresh()
        if receiver != nil && call != nil { presentMenu(); return }
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            presentMenu()
        } else {
            handle(model.toggle())
        }
    }

    private func handle(_ action: InputSwitch.Action) {
        update()
        switch action {
        case .applied: break
        case .confirm: presentMenu()
        case .blocked(let message): presentMenu(message)
        }
    }

    private func presentMenu(_ message: String? = nil) {
        guard let button = item?.button else { return }
        makeMenu(message).popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY - 4), in: button)
    }

    func makeMenu(_ message: String? = nil) -> NSMenu {
        model.refresh()
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ name: String, _ selector: Selector? = nil, enabled: Bool = true, checked: Bool = false) {
            let entry = NSMenuItem(title: name, action: selector, keyEquivalent: "")
            entry.target = self
            entry.isEnabled = selector != nil && enabled
            entry.state = checked ? .on : .off
            menu.addItem(entry)
        }
        if let receiver, let call {
            let state = CallPresentation.current(receiver, call, model)
            add(state.title)
            if state.action == .stop {
                add("停止通话", #selector(stopCall(_:)))
                menu.items.last?.representedObject = receiver.callID
            } else if state.action == .restore {
                add("恢复本机", #selector(recoverLocal))
            } else if state.action == .start {
                add("开始通话", #selector(resume))
            }
            menu.addItem(.separator())
            add("打开 Remote Audio", #selector(openBridge))
            add("通话设置与诊断…", #selector(settings), enabled: showSettings != nil)
            add("退出 Remote Audio", #selector(quit))
            return menu
        }
        add("当前输入  " + model.name)
        add("iPad  " + model.remote.label)
        if let note = message ?? model.error { add(note) }
        menu.addItem(.separator())
        add("恢复本机麦克风", #selector(local), enabled: model.inputs.device(.local) != nil && model.current != .local,
            checked: model.current == .local)
        add("切换前，请确认 iPad 已启动发送")
        add("使用 iPad 麦克风（BlackHole 2ch）", #selector(remote),
            enabled: model.canSelectRemote && model.current != .remote, checked: model.current == .remote)
        menu.addItem(.separator())
        add("打开 Remote Audio", #selector(openBridge))
        add("退出 Remote Audio", #selector(quit))
        return menu
    }

    @objc private func stopCall(_ item: NSMenuItem) {
        guard let receiver, let call else { return }
        CallPresentation.perform(.stop, receiver: receiver, call: call, inputs: model,
                                 session: item.representedObject as? UUID)
    }
    @objc private func recoverLocal() {
        guard let receiver, let call else { return }
        CallPresentation.perform(.restore, receiver: receiver, call: call, inputs: model, session: nil)
    }
    @objc private func resume() {
        guard let receiver, let call else { return }
        CallPresentation.perform(.start, receiver: receiver, call: call, inputs: model, session: nil)
    }
    @objc private func local() { handle(model.select(.local)) }
    @objc private func remote() { handle(model.select(.remote, confirmed: true)) }
    @objc private func settings() { showSettings?() }
    @objc private func openBridge() { showWindow() }
    @objc private func quit() { NSApp.terminate(nil) }
}

@MainActor
final class BridgeDelegate: NSObject, NSApplicationDelegate {
    private let slot = PairSlot.selected(.standard)
    private let hardware = CoreAudioInputs()
    lazy var receiver = Receiver(slot: slot, vault: PairingVault())
    lazy var inputs = InputSwitch(hardware: hardware) { [weak receiver] id in
        receiver?.inputState(blackHole: id) ?? .stopped
    }
    lazy var oneTouch = OneTouch(receiver: receiver, inputs: inputs, hardware: hardware,
                                 protector: InputWatch(), defaults: .standard)
    private var observers: [NSObjectProtocol] = []
    var openWindow: (() -> Void)?
    var showSettings: (() -> Void)?
    private var menuController: InputMenuController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let recovery = InputWatch.recover(hardware: hardware)
        if recovery == .needsHelp { receiver.status = "原麦克风不可用，请检查输入" }
        inputs.refresh()
        _ = oneTouch
        receiver.resumeConfirmedPairing()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.oneTouch.sleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.oneTouch.wake() }
        })
        menuController = InputMenuController(model: inputs, receiver: receiver, call: oneTouch) { [weak self] in
            self?.openWindow?()
            NSApp.activate()
        }
        menuController?.showSettings = { [weak self] in
            NSApp.activate()
            self?.showSettings?()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        oneTouch.shutdown()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    }
}
