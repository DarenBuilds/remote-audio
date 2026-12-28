import Foundation

enum PlaybackMode: UInt8, Codable {
    case off = 0
    case speaker = 1
    case headphones = 2
    case unsupported = 3
    case protectionUnavailable = 4
    case failed = 5

    var permitsAudio: Bool { self == .speaker || self == .headphones }

    var label: String {
        switch self {
        case .speaker: return "内置扬声器"
        case .headphones: return "耳机 / 外接音频"
        case .off: return "已关闭播放"
        case .unsupported: return "不支持当前音频设备"
        case .protectionUnavailable: return "外放回声消除未就绪"
        case .failed: return "播放未就绪"
        }
    }

    var instruction: String {
        switch self {
        case .off: return "请在 iPad 打开「双向通话」"
        case .unsupported: return "请用 iPad 内置扬声器或耳机重新开始"
        case .protectionUnavailable: return "外放回声消除未就绪，请在 iPad 重新开始"
        case .failed: return "请在 iPad 停止后重新开始"
        case .speaker, .headphones: return "等待 iPad 确认播放"
        }
    }
}

// Optional metadata only. Never transmit device names, serials, UIDs or
// system volume to the Mac. The gain is app-local, never a hardware command.
enum ReplyOutput: UInt8, Codable {
    case hfp = 1, media, lowEnergy, wired, usb, other
    var label: String {
        switch self {
        case .hfp: return "蓝牙通话 · HFP"
        case .media: return "蓝牙媒体 · A2DP"
        case .lowEnergy: return "蓝牙低功耗音频"
        case .wired: return "有线耳机"
        case .usb: return "USB 音频"
        case .other: return "外接设备"
        }
    }
}

enum AudioReadiness: UInt8, Codable {
    case starting = 0, repairing = 1, ready = 2
}

// Optional, versioned health feedback. Only counters and bounded enums cross
// the encrypted wire. This frame cannot request capture or enable playback.
struct PlaybackReport: Codable {
    let probe: UInt32
    let mode: PlaybackMode
    let voiceProcessing: Bool
    let queueFrames: Int
    let decoded: Int
    let rendered: Int
    let dropped: Int
    let underruns: Int
    let overflows: Int
    let residualBlocks: Int
    var audibleRenders: Int = 0
    // Absent in build 9. These fields are diagnostic only. Only the
    // independent listen request is allowed to open the sender.
    var readiness: AudioReadiness?
    var repairs: Int?
    var output: ReplyOutput?
    var gainDB: Int?
    // Only after a non-silent render of THIS negotiated return stream.
    // The lifetime counters above can include an earlier stream.
    var playedStream: UInt32?

    var instruction: String {
        switch readiness {
        case .starting: return "iPad 正在准备音频，请稍候"
        case .repairing: return "iPad 正在恢复音频，请稍候"
        case .ready, nil: return mode.instruction
        }
    }

    var valid: Bool {
        probe != 0 && (0...HeadphoneBuffer.capacity).contains(queueFrames) &&
        (playedStream == nil || (playedStream != 0 && mode.permitsAudio && audibleRenders > 0 && decoded > 0 && rendered > 0)) &&
        [decoded, rendered, dropped, underruns, overflows, residualBlocks, audibleRenders].allSatisfy { (0...Int.max / 2).contains($0) } &&
        (0...6).contains(repairs ?? 0) && (mode == .off || readiness == nil || readiness == .ready) &&
        (mode != .speaker || voiceProcessing) && (mode == .headphones || (output == nil && gainDB == nil)) &&
        [0, 6, 12].contains(gainDB ?? 0) && (output != .usb || (gainDB ?? 0) == 0)
    }
}

struct PlaybackLink {
    let report: PlaybackReport
    let roundTripMS: Int
    var description: String {
        let mode = report.mode
        guard mode.permitsAudio else { return report.instruction }
        let protection = mode == .speaker ? " · 回声消除已开" : ""
        let trim = (report.gainDB ?? 0) > 0 ? " · +\(report.gainDB ?? 0) dB" : ""
        return "\(report.output?.label ?? mode.label)\(protection)\(trim)\n网络往返 \(roundTripMS) ms · 缓冲 \(report.queueFrames / 48) ms"
    }
}
