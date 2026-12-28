#!/usr/bin/env python3
"""Read only compatible builds' aggregate diagnostics, with no connection or audio APIs."""
import argparse
import json
from pathlib import Path
import time

REPORT = Path.home() / "Library/Application Support/org.example.remoteaudio/diagnostics.json"


def summarize(samples):
    def percentile(values, p):
        return sorted(values)[int((len(values) - 1) * p)] if values else None

    frames = {}
    for snap in samples:
        if snap.get("build") not in ("11", "12", "13", "14", "15", "16", "17") or not snap.get("connected") or not snap.get("ipad"):
            continue
        feedback = snap["ipad"]
        frames[(snap["connections"], feedback["probe"])] = snap
    entries = list(frames.values())
    report = {
        "fresh_feedback_samples": len(entries),
        "requires_user_hearing_check": True,
        "network_type_and_uu_state": "not inferred",
        "speaker_path_active": False,
        "verified_terminal_segments": 0,
        "system_playback_segments": 0,
        "system_playback_without_mic_client": 0,
        "system_silence_heard_by_person": None,
        "headphone_path_active": False,
    }
    if len(entries) < 2:
        report["note"] = "缺少新版双向反馈。请核对两端版本、配对和网络。"
        return report
    rtt = [item["ipad"]["network_rtt_ms"] for item in entries]
    buffer_ms = [item["ipad"]["playout_queue_ms"] for item in entries]
    speaker = [item for item in entries if item["ipad"]["mode"] == "内置扬声器"
               and item["ipad"]["voice_processing"] and item["ipad"].get("input_ready") and item["tap_started"]
               and item["return_requested"] and item["return_enabled"]]

    headphones = [item for item in entries if item["ipad"]["mode"] == "耳机 / 外接音频"
                  and item["ipad"].get("input_ready") and item["tap_started"]
                  and item["return_requested"] and item["return_enabled"]]
    allowed = {"蓝牙通话 · HFP", "蓝牙媒体 · A2DP", "蓝牙低功耗音频", "有线耳机", "USB 音频", "外接设备"}
    paths = {item["ipad"].get("route_type") for item in headphones}

    def increase(key, ipad=False, items=speaker):
        result = 0
        for before, after in zip(items, items[1:]):
            if before["connections"] != after["connections"]:
                continue
            if ipad:
                before, after = before["ipad"], after["ipad"]
            result += max(0, after[key] - before[key])
        return result

    headphone_deltas = [increase(key, ipad, headphones) for key, ipad in
                        [("rendered_samples", False), ("return_frames", False), ("decoded", True), ("audible_renders", True)]]
    rendered = increase("audible_renders", True)
    up = increase("rendered_samples")
    decoded = increase("decoded", True)
    down = increase("return_frames")
    report.update({
        "sample_span_s": round(entries[-1]["time"] - entries[0]["time"], 1),
        "observed_reconnects": len(set(s["connections"] for s in entries)) - 1,
        "rtt_ms_p50": percentile(rtt, .50), "rtt_ms_p95": percentile(rtt, .95),
        "queue_ms_p50": percentile(buffer_ms, .50), "queue_ms_p95": percentile(buffer_ms, .95),
        "speaker_and_processing_samples": len(speaker),
        "headphone_feedback_samples": len(headphones),
        "headphone_routes": sorted(paths & allowed),
        "headphone_gain_db": sorted({item["ipad"].get("gain_db") for item in headphones
                                      if item["ipad"].get("gain_db") in (0, 6, 12)}),
        "headphone_path_active": min(headphone_deltas) > 0,
        "headphone_rendered_delta": headphone_deltas[-1],
        "owned_input_samples": sum(bool(item.get("input_owned")) for item in entries),
        "interrupted_samples": sum(bool(item.get("system_paused")) for item in entries),
        "max_reported_audio_repairs": max(item["ipad"].get("audio_repairs", 0) for item in entries),
        "mac_uplink_rendered_samples_delta": up,
        "mac_downlink_aac_submitted_delta": down,
        "ipad_decoded_delta": decoded, "ipad_audible_renders_delta": rendered,
        "ipad_underruns_delta": increase("underruns", True),
        "ipad_overflows_delta": increase("overflows", True),
        "ipad_dropped_delta": increase("dropped", True),
        "mac_trimmed_samples_delta": increase("trimmed_samples"),
        "residual_corrections_delta": increase("echo_blocks", True),
        "speaker_path_active": min(up, decoded, down, rendered) > 0
    })
    # Do not combine disconnected samples, an earlier tap's reply, or an
    # unconfirmed local source into an apparent end-to-end pass.
    def exclusive(x, *, allow_idle=False):
        return (x.get("build") in ("13", "14", "15", "16", "17") and x.get("terminal_negotiated") and x.get("duplex_requested")
                and x.get("input_owned") and x.get("audio_confirmed") and not x.get("system_paused")
                and (x.get("build") not in ("15", "16", "17") or (x.get("system_scope_authorized") and x.get("system_output_active")
                     and x.get("system_remote_playback_ready") and x.get("assistant_output_binding") == "systemMix"))
                and (x.get("assistant_input") == "remote" or
                     (allow_idle and x.get("build") in ("15", "16", "17") and x.get("assistant_input") == "idle"))
                and x.get("assistant_local_suppressed")
                and x.get("terminal_state") in ("routed", "played") and x.get("tap_started")
                and x.get("return_requested") and x.get("return_enabled") and x["ipad"].get("input_ready"))
    segments = [(a, b) for a, b in zip(entries, entries[1:])
             if a["build"] == b["build"] and exclusive(a, allow_idle=True) and exclusive(b, allow_idle=True)
             and a["connections"] == b["connections"] and 0 < b["time"] - a["time"] < 3.5
             and b["ipad"]["probe"] > a["ipad"]["probe"] and b.get("remote_playout_confirmed")
             and b["rendered_samples"] > a["rendered_samples"] and b["return_frames"] > a["return_frames"]
             and b["ipad"]["decoded"] > a["ipad"]["decoded"]
             and b["ipad"]["audible_renders"] > a["ipad"]["audible_renders"]]
    pairs = [(a, b) for a, b in segments if exclusive(a) and exclusive(b)]
    system_playback = [(a, b) for a, b in segments if a["build"] in ("15", "16", "17")]
    report["system_playback_segments"] = len(system_playback)
    report["system_playback_without_mic_client"] = sum(
        a.get("assistant_input") == b.get("assistant_input") == "idle" for a, b in system_playback)
    report["verified_terminal_segments"] = len(pairs)
    report["exclusive_input_observations"] = sum(bool(exclusive(x)) for x in entries)
    report["exclusive_recent_signal_samples"] = sum(bool(exclusive(x) and x.get("recent_input_signal")) for x in entries)
    if system_playback and not pairs:
        report["note"] = "已检测到整机声音在远端播放。仍需在使用麦克风的应用中确认实际收音，并由本人核对两地听感。"
    elif any(x.get("build") in ("13", "14", "15", "16", "17") and x.get("duplex_requested") for x in entries):
        report["note"] = ("同一通话内收音来源、播放隔离及远端渲染均有证据，仍须核对两地听感。"
                          if pairs else "未同时确认实际收音和远端播放。请核对通话状态，不能仅凭传输计数判定。")
    elif report["headphone_path_active"]:
        report["note"] = "耳机链路计数有增长。需本人核对佩戴的耳机、实际响度、打断与回声。"
    elif len(headphones) >= 2:
        report["note"] = "耳机双向信号不足，请核对助手是否发声、输入状态和系统权限。"
    elif len(speaker) < 2:
        report["note"] = "没有持续的外放回传。请检查 iPad 双向通话开关、内置路由、所选助手和系统音频权限。"
    elif not up:
        report["note"] = "Mac 虚拟输入没有新增播放样本。请先检查上行。"
    elif not down:
        report["note"] = "Mac 没有新增回复数据。请让助手发声，并检查助手选择和系统音频权限。"
    elif not decoded:
        report["note"] = "Mac 提交了回复，iPad 未解码。请检查连接、回传开关和设备路由。"
    elif not rendered:
        report["note"] = "iPad 解码后没有渲染出明显声音。请检查助手是否静音以及播放状态。"
    else:
        report["note"] = "双向计数都有增长。仍需本人核对 5G、UU、听感、迟延和回声。"
    return report


def explain_ipad(data):
    """Read a user-provided diagnostics copy. No device, voice or pairing data access."""
    if data.get("build") not in ("10", "11", "12", "13", "17"):
        return {"supported": False, "note": "此前的版本没有保留完整的停止前状态，不能据此推断语音处理是否失败。"}
    before = data.get("before_stop", {})
    audio = data.get("audio", {})
    issue = audio.get("last_issue", {})
    current = audio.get("current", {})
    table = {
        "engine_stopped": "音频引擎已停止",
        "input_stalled": "引擎在运行，但麦克风回调中断",
        "output_stalled": "播放回调已中断",
        "no_playback": "播放设备不可用",
        "no_output_callback": "未收到播放回调",
        "terminal_failed": "未能完成远端通话接管",
        "no_input_callback": "引擎启动后始终没有麦克风回调",
        "processing_unavailable": "外放的语音处理未就绪",
        "route_incomplete": "输入或输出设备暂时缺失",
        "route_disconnected": "音频设备被断开",
        "route_changed": "音频设备发生变化",
        "interruption_began": "系统发出通话中断通知",
        "interruption_ended": "系统中断结束",
        "interruption_limit": "音频反复被中断",
        "interruption_timeout": "音频暂停超过 45 秒",
        "resume_not_allowed": "系统没有允许自动恢复",
        "reactivation_failed": "重新启用音频设备失败",
        "reactivation_denied": "重新启用音频设备重试已用尽",
        "resume_original_route": "重新确认原来的麦克风和输出",
        "bluetooth_profile_change": "蓝牙通话和媒体通道发生变化",
        "resume_route_changed": "恢复时设备已变化",
        "system_restriction": "系统禁止继续使用当前设备",
        "hardware_mic_muted": "设备关闭内置麦克风",
        "device_locked": "设备锁定",
        "network_expired": "连接已超时",
        "busy": "已有其他设备在通话",
        "media_services_reset": "音频服务已重置",
        "media_services_lost": "音频服务暂不可用",
        "recovery_exhausted": "有限次数的恢复已经用完",
        "start_failed": "音频配置或启动失败",
        "encoder_failed": "麦克风编码失败",
        "mac_stop": "Mac 已停止接收",
        "user_stop": "iPad 主动停止",
        "network_configuration_failed": "连接配置失败",
        "hello_failed": "连接确认失败",
    }
    def describe(key):
        return table.get(key, "未记录") if isinstance(key, str) else "未记录"

    def state(snapshot):
        values = {k: v for k, v in snapshot.items()
                  if k in ("after_ms", "running", "graph_ready", "voice_processing", "same_route", "attempt",
                           "tap_count", "output_callbacks", "playback_required", "last_input_age_ms", "tap_frames", "tap_rate", "peer_ready",
                           "sending", "error_code", "return_decoded", "return_rendered", "paused",
                           "interruption_reason", "should_resume", "resume_attempts")
                  and isinstance(v, (int, float, bool))}
        # Only known stage and plan enums, never an arbitrary string from
        # the device. Distinguish an activation failure from a failed tap.
        unit = {"engine": "标准通话引擎", "voiceUnit": "备用语音处理单元", "microphone": "仅麦克风"}
        stages = {"reactivate": "重新启用原设备", "category": "配置音频会话", "activate": "启用音频设备", "voice_unit": "启动备用语音处理",
                  "voice_processing": "启用回声消除", "connect": "连接播放节点",
                  "input_format": "读取麦克风格式", "prepare": "准备通话引擎",
                  "engine_start": "启动通话引擎", "started": "已启动", "idle": "空闲"}
        device = snapshot.get("device", {})
        if isinstance(snapshot.get("plan"), str) and snapshot["plan"] in unit:
            values["path"] = unit[snapshot["plan"]]
        if isinstance(device, dict):
            if isinstance(device.get("stage"), str) and device["stage"] in stages:
                values["stage"] = stages[device["stage"]]
            values.update({k: v for k, v in device.items()
                           if k in ("sample_rate", "io_ms", "input_hz", "input_channels",
                                    "hw_input_channels", "hw_output_channels", "microphone_available",
                                    "input_processing", "output_processing", "bypassed", "unit_processing",
                                    "system_output_volume", "input_latency_ms", "output_latency_ms", "other_audio")
                           and isinstance(v, (int, float, bool))})
        safe_routes = {"in:MicrophoneBuiltIn", "in:HeadsetMicrophone", "in:MicrophoneWired", "in:BluetoothHFP", "in:BluetoothLE",
                       "out:Speaker", "out:BluetoothHFP", "out:BluetoothA2DPOutput", "out:BluetoothA2DP",
                       "out:BluetoothLE", "out:Headphones", "out:USBAudio", "in:USBAudio"}
        if isinstance(snapshot.get("route"), list):
            values["ports"] = [port for port in snapshot["route"] if isinstance(port, str) and port in safe_routes]
        return values
    events = audio.get("events", [])
    problems = [event for event in events if event.get("event") in table]
    levels = before.get("headphone_level", data.get("headphone_level", {}))
    return {
        "supported": True,
        "reply_level": {key: value for key, value in levels.items()
                        if key in ("gain_db", "limited_blocks", "peak", "playback_rms", "decoded_rms")
                        and isinstance(value, (int, float))} if isinstance(levels, dict) else {},
        "stop": describe(data.get("stop_cause")),
        "before_stop": state(before),
        "now": state(current),
        "latest_audio_issue": describe(issue.get("event")),
        "latest_issue_state": state(issue),
        "audio_events": [{"cause": describe(event.get("event")), **state(event)} for event in problems],
        "audio_repairs": int(audio.get("recovery_count", 0)),
        "transport_reconnects": int(data.get("reconnect_count", 0)),
        "transport_ms": {k: data[k] for k in ("last_transport_ready_ms", "last_peer_ready_ms", "last_disconnect_ms")
                         if isinstance(data.get(k), int)},
        "requires_user_hearing_check": True
    }


def test():
    def sample(i):
        return dict(build="12", connected=True, time=i, connections=1,
                    tap_started=True, return_requested=True, return_enabled=True,
                    rendered_samples=i*48000, return_frames=i*46, trimmed_samples=0,
                    ipad=dict(mode="内置扬声器", voice_processing=True, input_ready=True, probe=i,
                              network_rtt_ms=60+i, playout_queue_ms=35, audible_renders=i*32,
                              decoded=i*45, underruns=0, overflows=0, dropped=0, echo_blocks=0))
    p, q = sample(1), sample(2)
    for x in (p, q):
        x.update(build="13", terminal_negotiated=True, duplex_requested=True, input_owned=True,
                 audio_confirmed=True, assistant_input="remote", assistant_local_suppressed=True,
                 terminal_state="played", remote_playout_confirmed=True)
    assert summarize([p, q])["verified_terminal_segments"] == 1
    system = dict(build="17",system_scope_authorized=True,system_output_active=True,
                  system_remote_playback_ready=True,assistant_output_binding="systemMix")
    a,b = dict(p,**system),dict(q,**system)
    assert summarize([a,b])["verified_terminal_segments"] == 1
    assert summarize([dict(a,build="16"),dict(b,build="16")])["verified_terminal_segments"] == 1
    assert summarize([dict(a,build="15"),dict(b,build="15")])["verified_terminal_segments"] == 1
    assert summarize([dict(a,build="15"),b])["verified_terminal_segments"] == 0
    for key in system.keys()-{"build"}:
        assert summarize([a,dict(b,**{key:False})])["verified_terminal_segments"] == 0
    assert summarize([a,dict(b,assistant_input="idle")])["verified_terminal_segments"] == 0
    idle = [dict(s,assistant_input="idle") for s in (a,b)]
    assert summarize(idle)["system_playback_segments"] == 1
    assert summarize(idle)["system_playback_without_mic_client"] == 1
    assert summarize(idle)["verified_terminal_segments"] == 0
    assert summarize([a,b])["system_playback_without_mic_client"] == 0
    assert summarize([p,b])["system_playback_segments"] == 0
    for field, bad in (("assistant_input","original"), ("system_scope_authorized",False),
                       ("system_output_active",False), ("system_remote_playback_ready", False),
                       ("assistant_output_binding", "primary"), ("remote_playout_confirmed",False),
                       ("connections",2), ("time",8)):
        assert summarize([idle[0],dict(idle[1],**{field:bad})])["system_playback_segments"] == 0
    print("PASS: system playback and actual microphone client are separate evidence")
    for field, bad in (("assistant_input", "original"), ("assistant_local_suppressed", False),
                       ("connections", 2), ("system_paused", True), ("time", 6), ("terminal_state", "preparing"),
                       ("remote_playout_confirmed", False)):
        assert summarize([p, dict(q, **{field: bad})])["verified_terminal_segments"] == 0
    a, b, c = [sample(i) for i in [1, 2, 3]]
    assert not summarize([])["speaker_path_active"]
    assert not summarize([a, a])["speaker_path_active"]
    res = summarize([a, b, b, c])
    assert res["speaker_path_active"] and res["fresh_feedback_samples"] == 3
    assert res["ipad_audible_renders_delta"] == 64 and res["rtt_ms_p50"] == 62
    b["ipad"]["audible_renders"] = a["ipad"]["audible_renders"]
    assert not summarize([a, b])["speaker_path_active"]
    b = sample(2)
    b["ipad"]["mode"] = "耳机 / 外接音频"
    assert not summarize([a, b])["speaker_path_active"]
    b = sample(2)
    b["connections"] = 2
    assert not summarize([a, b])["speaker_path_active"]
    b = sample(2)
    b["build"] = "9"
    assert not summarize([a, b])["speaker_path_active"]
    x = sample(2)
    x["ipad"]["input_ready"] = False
    assert not summarize([a, x])["speaker_path_active"]
    headset_a, headset_b = sample(1), sample(2)
    for entry in (headset_a, headset_b):
        entry["ipad"].update(mode="耳机 / 外接音频", route_type="蓝牙通话 · HFP", gain_db=6)
    summary = summarize([headset_a, headset_b])
    assert summary["headphone_path_active"] and not summary["speaker_path_active"]
    assert summary["headphone_routes"] == ["蓝牙通话 · HFP"] and summary["headphone_gain_db"] == [6]
    legacy = {"voice_processing": False, "route": ["in:MicrophoneBuiltIn", "out:Speaker"]}
    assert not explain_ipad(legacy)["supported"]
    issue = dict(event="engine_stopped", after_ms=900, same_route=True, running=False, plan="engine",
                 device=dict(stage="engine_start", input_hz=48000, unknown="NEVER_PRINT"))
    saved = dict(build="12", voice_processing=False, stop_cause="user_stop",
                 before_stop=dict(voice_processing=True, running=True, tap_count=12),
                 audio=dict(last_issue=issue, events=[issue], recovery_count=1), last_disconnect_ms=2000,
                 reconnect_count=1, secret="NEVER_PRINT")
    result = explain_ipad(saved)
    assert result["before_stop"]["voice_processing"] and result["latest_issue_state"]["same_route"]
    assert result["latest_issue_state"]["after_ms"] < result["transport_ms"]["last_disconnect_ms"]
    assert result["latest_issue_state"]["stage"] == "启动通话引擎"
    assert result["latest_issue_state"]["input_hz"] == 48000
    assert "NEVER_PRINT" not in str(result)
    saved.update(heading="NEVER_PRINT", headphone_level={"gain_db": 6, "debug": "NEVER_PRINT"})
    saved["before_stop"]["route"] = ["in:BluetoothHFP", "out:BluetoothHFP", "NEVER_PRINT"]
    result = explain_ipad(saved)
    assert result["reply_level"] == {"gain_db": 6} and "NEVER_PRINT" not in str(result)
    assert len(result["before_stop"]["ports"]) == 2
    print("PASS: pre-stop iPad evidence kept separate from inactive metadata")
    print("PASS: synthetic diagnostic snapshots, stale probes, silent render, headphones, reconnect and old build")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--self-test", action="store_true")
    group.add_argument("--seconds", type=int, help="在本人配合测试时，只读汇总 10 到 300 秒的计数器")
    group.add_argument("--ipad-diagnostic", type=Path, help="只读分析已获授权的 iPad 诊断副本")
    args = parser.parse_args()
    if args.self_test:
        test()
    elif args.ipad_diagnostic:
        if args.ipad_diagnostic.stat().st_size > 512000:
            parser.error("诊断文件过大")
        print(json.dumps(explain_ipad(json.loads(args.ipad_diagnostic.read_bytes())), ensure_ascii=False, indent=2))
    else:
        if not 10 <= args.seconds <= 300:
            parser.error("请指定 10 到 300 秒")
        start = time.time()
        end = time.monotonic() + args.seconds
        samples = []
        while time.monotonic() < end:
            try:
                info = json.loads(REPORT.read_bytes())
                if start <= info["time"] <= time.time() + 1 and (not samples or info["time"] > samples[-1]["time"]):
                    samples.append(info)
            except (OSError, ValueError, KeyError, TypeError):
                pass
            time.sleep(.45)
        print(json.dumps(summarize(samples), ensure_ascii=False, indent=2))
