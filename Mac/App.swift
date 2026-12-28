import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins

// The labels and identifiers are part of the native controls. An isolated
// SwiftUI host can check their actual layout without Accessibility permission.
#if DUPLEX_TESTS && PAIRING_ISOLATED
@MainActor enum CallLayout {
    static var elements = [String: (label: String, frame: CGRect)]()
}
#endif
private extension View {
    @MainActor func callElement(_ id: String, _ label: String) -> some View {
        let tagged = accessibilityLabel(Text(label)).accessibilityIdentifier(id)
        #if DUPLEX_TESTS && PAIRING_ISOLATED
        return tagged.onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
            CallLayout.elements[id] = (label, frame)
        }
        #else
        return tagged
        #endif
    }
}

struct ReceiverView: View {
    @ObservedObject var receiver: Receiver
    @ObservedObject var inputSwitch: InputSwitch
    @ObservedObject var oneTouch: OneTouch
    @State private var pairingShown = false
    @State private var confirmNew = false
    @State private var confirmOriginal = false
    @State private var confirmDismiss = false
    @State private var host = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(MicAppearance.name)
                    .font(.system(size: 19, weight: .semibold))
                    .callElement("product-name", MicAppearance.name)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    host = receiver.suggestedHost
                    pairingShown.toggle()
                } label: { Image(systemName: "qrcode") }
                    .buttonStyle(MicIconButtonStyle())
                    .help("配对与恢复").callElement("pairing", "配对与恢复")
                    .popover(isPresented: $pairingShown, arrowEdge: .bottom) { pairingView }
                    .onChange(of: pairingShown) { _, shown in if !shown { receiver.hidePairingCode() } }
            }
            CallBody(receiver: receiver, inputs: inputSwitch, call: oneTouch, audio: receiver.assistant)
        }
        .padding(.horizontal, 18).padding(.bottom, 15).padding(.top, 26)
        .frame(width: 320).frame(minHeight: 220)
        .background(MicAppearance.canvas.ignoresSafeArea())
        .foregroundStyle(MicAppearance.ink).tint(MicAppearance.accent)
        .preferredColorScheme(.dark)
        .onAppear { host = receiver.pairing?.host ?? "" }
    }
    private var pairingView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("配对与恢复").font(.system(size: 18, weight: .semibold))
                Spacer()
                Button { pairingShown = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("关闭配对")
            }
            Picker("配对设备", selection: Binding(get: { receiver.slot }, set: { slot in
                receiver.selectSlot(slot)
                host = receiver.suggestedHost
            })) {
                ForEach(PairSlot.allCases, id: \.rawValue) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).disabled(!receiver.canChangePair)
            if receiver.active {
                Text(receiver.connected ? "正在通话。请先停止通话。" : "如需更换设备或配对，请先暂停待命。")
                if !receiver.connected {
                    Button("暂停待命") { oneTouch.listen(false) }
                }
            } else {
                if receiver.pairing == nil {
                    Button(receiver.mainAction) { receiver.recoverPairing() }
                        .buttonStyle(MicPrimaryButtonStyle()).disabled(receiver.pairingBusy)
                    Text("若系统询问 Remote Audio 能否访问原配对，请本人决定。恢复后无需重新扫码。")
                        .font(.caption).foregroundStyle(MicAppearance.muted)
                }
                Text(receiver.pairingFailure == nil ? (receiver.status == "已停止" ? "已暂停" : receiver.status) : "配对未恢复，请检查系统授权。").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(receiver.pairingFailure != nil ? MicAppearance.accent : MicAppearance.ink)
                if receiver.hasUnverifiedPair {
                    HStack {
                        Button("重试验证新配对") { receiver.verifyNewPairing() }
                        Button("放弃重试") { confirmDismiss = true }
                    }.disabled(!receiver.canChangePair)
                }
                if let url = receiver.pairingCode, let qr = qrImage(url.absoluteString) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 180, height: 180)
                        .padding(12).background(Color.white)
                        .frame(maxWidth: .infinity).accessibilityLabel("独立配对码，请勿分享")
                    Text("用 " + receiver.slot.label + " 上的 Remote Audio 扫码。请勿拍照或分享。")
                        .font(.caption)
                } else if receiver.pairing != nil && receiver.isIndependent {
                    Button("显示独立配对码") { receiver.showIndependentCode() }.disabled(!receiver.canChangePair)
                }
                TextField("本机的 Tailscale IPv4 地址", text: $host)
                    .textFieldStyle(.roundedBorder).disabled(!receiver.canChangePair)
                if receiver.pairing != nil {
                    Button("确认地址") { receiver.updateHost(host) }.disabled(!receiver.canChangePair)
                }
                Divider()
                if receiver.canResetSelection {
                    Button("切回原配对") { confirmOriginal = true }.disabled(!receiver.canChangePair)
                }
                Button("另建独立配对…") { confirmNew = true }
                    .disabled(!receiver.canChangePair || host.isEmpty || receiver.hasUnverifiedPair)
                    .accessibilityIdentifier("create-separate-pair")
                Text("首次使用或无法恢复时可另建。保留两端原记录，需要新版扫码一次。")
                    .font(.caption).foregroundStyle(MicAppearance.muted)
            }
        }.padding(20).frame(width: 312).background(MicAppearance.canvas)
            .foregroundStyle(MicAppearance.ink).tint(MicAppearance.accent).preferredColorScheme(.dark)
            .onChange(of: receiver.pairing?.host) { _, value in if let value { host = value } }
            .alert("为这台" + receiver.slot.label + "另建独立配对？", isPresented: $confirmNew) {
                Button("取消", role: .cancel) {}
                Button("保留原记录并新建") { receiver.createIndependentPairing(host) }
            } message: {
                Text("会生成新的配对码。旧记录保持原样。请用 Remote Audio 扫码，并重新确认通话授权。")
            }
            .alert("放弃这次验证？", isPresented: $confirmDismiss) {
                Button("取消", role: .cancel) {}
                Button("放弃重试") { receiver.dismissPending() }
            } message: { Text("这次未验证的配对将无法再启用。现用配对不变，不删除钥匙串记录。") }
            .alert("切回原配对？", isPresented: $confirmOriginal) {
                Button("取消", role: .cancel) {}
                Button("恢复原配对") { receiver.recoverPairing(original: true) }
            } message: { Text("仅在系统允许且校验通过后切回。两端需要选择相同的配对。") }
    }
    func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8)
        guard let output = filter.outputImage, let cg = CIContext().createCGImage(output.transformed(by: .init(scaleX: 6, y: 6)), from: output.extent.applying(.init(scaleX: 6, y: 6))) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 180, height: 180))
    }
}

private struct CallBody: View {
    @ObservedObject var receiver: Receiver
    @ObservedObject var inputs: InputSwitch
    @ObservedObject var call: OneTouch
    @ObservedObject var audio: ReturnController
    @State private var consent: OneTouch.SystemConsent?
    var body: some View {
        let state = CallPresentation.current(receiver, call, inputs)
        let session = receiver.callID
        VStack(spacing: 0) {
            Spacer(minLength: 5)
            if state.inCall {
                MicWaveform(level: max(receiver.meter, audio.level), active: true, height: 32)
                    .accessibilityLabel("通话音量")
            } else {
                Image(systemName: state.warning ? "exclamationmark.circle" :
                    (receiver.connected ? "waveform" : (receiver.slot == .tablet ? "ipad.landscape" : "iphone")))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(MicAppearance.accent)
                    .frame(width: 32, height: 32)
                    .background(MicAppearance.surface, in: Circle())
                    .accessibilityHidden(true)
            }
            VStack(spacing: 4) {
                Text(state.title).font(.system(size: 18, weight: .semibold))
                Text(state.detail).font(.system(size: 13))
                    .foregroundStyle(MicAppearance.muted)
                    .lineSpacing(2)
            }
            .padding(.top, 4)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .callElement("call-status", state.title + "。" + state.detail)
            Spacer(minLength: 9)
            if let title = state.button {
                Button {
                    consent = CallPresentation.perform(state.action, receiver: receiver, call: call,
                                                       inputs: inputs, session: session)
                } label: {
                    HStack(spacing: 8) {
                        if state.action == .stop {
                            Image(systemName: "stop.fill").font(.system(size: 12)).accessibilityHidden(true)
                        }
                        Text(title)
                    }
                }
                .callElement("connect-or-restore", title)
                .buttonStyle(MicPrimaryButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .alert(item: $consent) { item in
            Alert(title: Text("允许整机通话？"), message: Text(item.text),
                  primaryButton: .default(Text("允许并待命")) { call.confirmSystem(item) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }
}

private struct CallDetails: View {
    @ObservedObject var receiver: Receiver
    @ObservedObject var call: OneTouch
    @ObservedObject var audio: ReturnController
    @State private var revoke = false
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("通话设置").font(.headline).accessibilityAddTraits(.isHeader)
            Text(call.enabled ? "已允许这台 " + receiver.slot.label + " 在通话时使用 Mac 的声音和通知。" :
                "整机通话尚未允许。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if call.enabled {
                if !receiver.connected {
                    Button(call.listening ? "暂停待命" : "恢复待命") { call.listen(!call.listening) }
                }
                Button("撤销整机通话授权", role: .destructive) { revoke = true }
            }
            Divider()
            DisclosureGroup("诊断", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("通话设备 · " + receiver.slot.label)
                    Text("远端输入 · " + (call.ownsInput ? "已切换" : "未切换"))
                    Text("实际收音 · " + source)
                    Text("本机播放 · " + (audio.localPlaybackSuppressed ? "已暂停" : (audio.releasing ? "恢复中" : "正常")))
                    if let link = audio.link {
                        Text("网络往返 · \(link.roundTripMS) 毫秒")
                        Text("解码 \(link.report.decoded) 帧 · 播放 \(link.report.audibleRenders) 次")
                    }
                    if let failure = audio.failure { Text(failure).foregroundStyle(MicAppearance.accent) }
                    else if audio.awaitingSystemAudio { Text("还没有检测到 Mac 播放声音。请检查系统音频录制权限。") }
                    if let error = receiver.pairingFailure { Text(error.localizedDescription) }
                    Text("诊断不含语音或配对密钥。").foregroundStyle(.secondary)
                }.font(.caption).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            Divider()
            LabeledContent("版本", value: MicAppearance.version).font(.caption)
        }.padding(20).frame(width: 320).background(MicAppearance.canvas)
            .foregroundStyle(MicAppearance.ink).tint(MicAppearance.accent).preferredColorScheme(.dark)
            .alert("撤销整机通话授权？", isPresented: $revoke) {
                Button("取消", role: .cancel) {}
                Button("撤销", role: .destructive) { call.disable("已撤销通话授权") }
            } message: { Text("当前通话会停止，原配对保留。下次需要在 Mac 重新允许。") }
    }
    private var source: String {
        switch call.observedInput {
        case .remote: return receiver.slot.label
        case .original: return "本机"
        case .idle: return "暂无应用使用麦克风"
        case .other: return "有应用使用其他麦克风"
        case .unknown: return "尚未确认"
        }
    }
}

#if !DUPLEX_TESTS
@main enum BridgeEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.count >= 2 && args[1] == InputWatch.command {
            if args.count == 3, let token = UUID(uuidString: args[2]) {
                InputWatch.watch(token: token, hardware: CoreAudioInputs())
            }
            return
        }
        RemoteMicMac.main()
    }
}

struct RemoteMicMac: App {
    @NSApplicationDelegateAdaptor(BridgeDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        Window(MicAppearance.name, id: "duplex") {
            ReceiverView(receiver: delegate.receiver, inputSwitch: delegate.inputs, oneTouch: delegate.oneTouch)
                .onAppear {
                    let action = openWindow
                    delegate.openWindow = { action(id: "duplex") }
                    let settings = openSettings
                    delegate.showSettings = { settings() }
                }
                .onDisappear {
                    if !delegate.oneTouch.enabled { delegate.receiver.stop() }
                }
        }.windowResizability(.contentSize).windowStyle(.hiddenTitleBar)
            .defaultSize(width: 320, height: 220)
        Settings {
            CallDetails(receiver: delegate.receiver, call: delegate.oneTouch, audio: delegate.receiver.assistant)
        }.windowResizability(.contentSize)
    }
}
#endif
