import SwiftUI
import Combine

enum MicAppearance {
    static let name = "Remote Audio"
    static let canvas = Color(red: 5/255, green: 5/255, blue: 5/255)
    static let ink = Color.white
    static let muted = Color(white: 0.76)
    static let surface = Color(white: 0.13)
    static let accent = Color(red: 1, green: 149/255, blue: 0)
    static let idle = Color(white: 0.54)
    static var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(release) (\(build))"
    }
}

struct MicIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 17, weight: .medium))
            .frame(width: 36, height: 36)
            .foregroundStyle(MicAppearance.ink)
            .background(MicAppearance.surface, in: RoundedRectangle(cornerRadius: 12))
            .opacity(configuration.isPressed ? 0.7 : 1)
            #if os(iOS)
            .padding(4)
            #endif
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}
struct MicPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 16, weight: .semibold))
            .frame(maxWidth: .infinity).frame(height: 46)
            .foregroundStyle(.black)
            .background(MicAppearance.ink, in: RoundedRectangle(cornerRadius: 12))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

// Show recent measured levels, not an ornamental animation that moves in silence.
struct MicWaveform: View {
    let level: Float
    let active: Bool
    var height: CGFloat = 70
    @State private var history = Array(repeating: Float(0), count: 24)
    @State private var peak: Float = 0
    @State private var envelope: Float = 0
    // Keep the publisher's identity across input updates. Creating it in body
    // continually cancels/restarts the subscription under live audio input.
    @State private var ticker = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<24, id: \.self) { index in
                Capsule().fill(active ? MicAppearance.accent : MicAppearance.idle)
                    .frame(width: 5, height: 5 + CGFloat(active ? history[index] : 0) * max(0, height - 10))
            }
        }.frame(maxWidth: .infinity).frame(height: height)
            .animation(reduceMotion ? nil : .linear(duration: 1.0 / 30), value: history)
            // Read the full meter as a status, including while its bars are only five points high.
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int((active ? Self.visibleLevel(level) : 0) * 100))%")
            .onChange(of: level) { _, value in
                peak = max(peak, value.isFinite ? max(0, value) : 0)
            }
            .onReceive(ticker) { _ in
                guard active else { return }
                let current = level.isFinite ? max(0, level) : 0
                // Logarithmic display only: quiet speech remains visible without
                // altering the recorded/transmitted samples or moving in silence.
                let target = Self.visibleLevel(max(peak, current))
                envelope = max(target, envelope * 0.76)
                if envelope < 0.005 { envelope = 0 }
                history.removeFirst(); history.append(envelope); peak = 0
            }
            .onAppear { reset() }
            .onChange(of: active) { _, _ in reset() }
    }
    private func reset() {
        history = Array(repeating: 0, count: 24); peak = 0; envelope = 0
    }
    private static func visibleLevel(_ rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels + 60) / 42))
    }
}

/// Compact connection/send state glyph next to the status label.
enum MicLinkPhase: Equatable {
    case idle
    case connecting
    case sending
    case error
    static func from(status: String, active: Bool, sending: Bool = false, connected: Bool = false) -> MicLinkPhase {
        let errorHints = ["失败", "中断", "超时", "无效", "不匹配", "请允许", "未安装", "请先", "请粘贴", "请扫描", "配对码无效", "配对链接无效"]
        if errorHints.contains(where: { status.contains($0) }) { return .error }
        if sending || status == "传送中" || status.hasPrefix("正在传送") { return .sending }
        if status == "未连接" || status == "未启动" || status == "已停止" || status == "已配对" { return .idle }
        if active || connected || status == "连接中" || status == "重新连接中" || status == "准备连接" || status == "等待连接" || status.hasPrefix("正在连接") || status.hasPrefix("正在重新连接") || status.hasPrefix("正在准备") {
            return .connecting
        }
        return .idle
    }
}

struct MicStatusIndicator: View {
    let phase: MicLinkPhase
    var level: Float = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false
    var body: some View {
        Group {
            switch phase {
            case .idle:
                Circle().fill(MicAppearance.idle).frame(width: 8, height: 8)
            case .error:
                Circle().fill(MicAppearance.accent).frame(width: 8, height: 8)
            case .connecting:
                Circle()
                    .fill(MicAppearance.accent)
                    .frame(width: 8, height: 8)
                    .opacity(reduceMotion ? 1 : (pulse ? 0.25 : 1))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
                    .onChange(of: phase) { _, _ in pulse = true }
            case .sending:
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { index in
                        Capsule().fill(MicAppearance.accent)
                            .frame(width: 3, height: barHeight(index))
                    }
                }
                .frame(width: 14, height: 12)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: level)
            }
        }
        .accessibilityHidden(true)
    }
    private func barHeight(_ index: Int) -> CGFloat {
        let base: Float = reduceMotion ? 0.55 : max(0.2, min(1, level * 4 + 0.25))
        let factor: Float = [0.55, 1.0, 0.7][index]
        return CGFloat(4 + base * factor * 8)
    }
}

struct MicStatusLabel: View {
    let status: String
    let phase: MicLinkPhase
    var level: Float = 0
    var muted: Bool = false
    private var display: String {
        if muted { return "Mac 已静音" }
        switch status {
        case "连接中": return "正在连接 Mac"
        case "重新连接中": return "正在重新连接"
        case "传送中": return "正在传送声音"
        case "准备连接": return "正在准备连接"
        case "等待连接": return "等待设备连接"
        case "已连接": return "已连接，等待声音"
        case "未连接": return "尚未连接"
        case "未启动": return "尚未连接"
        case "已配对": return "已配对，可以开始"
        case "已停止": return "已停止"
        default: return status
        }
    }
    var body: some View {
        HStack(spacing: 8) {
            MicStatusIndicator(phase: phase, level: level)
            Text(display)
                .font(.system(size: 15))
                .foregroundStyle(phase == .error ? MicAppearance.accent : MicAppearance.muted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(display)
    }
}
