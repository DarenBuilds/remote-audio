#!/bin/zsh
# All media sources and destinations are synthetic or offline. No real iPad,
# physical audio, private pairing key or system microphone change is required.
set -euo pipefail
cd "${0:A:h:h}"
if (( $# )); then print "Usage: scripts/verify-duplex.sh"; exit 2; fi
mkdir -p build artifacts
date +%s > build/duplex-verification.started
scripts/test-pairing-url.sh | tee build/duplex-links.log
scripts/test-phone-pairing-presentation.sh | tee build/duplex-presentation.log
scripts/test-duplex.sh
zsh scripts/test-pairing-upgrade.sh
zsh scripts/test-duplex-guard.sh
zsh scripts/test-duplex-onetouch.sh
zsh scripts/test-system-audio.sh
zsh scripts/test-brand.sh
python3 scripts/check-duplex-session.py --self-test
python3 -B scripts/observe-system-call.py --self-test
scripts/verify-transport.sh
scripts/test-duplex-speech.sh
swiftc -D DUPLEX_TESTS -D PAIRING_ISOLATED -parse-as-library Shared/*.swift Mac/*.swift \
  e2e/duplex/{Signals,MockMac,Preview}.swift -o build/preview-mac
build/preview-mac
scripts/build-duplex.sh sim
scripts/build-duplex-fixtures.sh
python3 scripts/verify-duplex-simulator.py
python3 - <<'PY'
from pathlib import Path
import json, os
history = False  # Independent snapshot without private Git history.

start = int(Path("build/duplex-verification.started").read_text())
root = Path("artifacts")
def result(name):
    path = root / (name + ".json")
    data = json.loads(path.read_text())
    if path.stat().st_mtime < start or data.get("passed") is not True:
        raise SystemExit("Missing current pass for " + name)
    return data

def checks(log):
    return sum(line.startswith("PASS ") for line in Path(log).read_text().splitlines())

for image in ("mac-pair-upgrade", "mac-pair-denied", "mac-pair-restored", "mac-idle", "mac-automatic", "mac-terminal", "mac-system-active", "mac-system-denied", "mac-system-conflict", "mac-standby", "mac-waiting", "mac-active", "mac-restore", "ipad-idle", "ipad", "ipad-paused", "ipad-headphones"):
    path = root / ("duplex-" + image + ".png")
    if path.stat().st_mtime < start or path.stat().st_size < 1000:
        raise SystemExit("Missing preview " + image)
brand = result("brand-mac")
if len(brand["checks"]) < 22 or not all(brand["checks"].values()):
    raise SystemExit("Incomplete Mac interface checks")
system_audio = result("system-audio")
if len(system_audio["checks"]) < 75 or not all(system_audio["checks"].values()):
    raise SystemExit("Incomplete system audio tests")
room = result("duplex-acoustic")
holdout = result("duplex-holdout")["holdout"]
if len(holdout) != 9 or not all(case["passed"] for case in holdout):
    raise SystemExit("Missing independent acoustic checks")
speech = result("duplex-speech")
transport = result("transport")
impaired = result("duplex-impaired")
jitter = result("duplex-jitter")
terminal_host = result("duplex-terminal-mac")
terminal_ipad = result("duplex-terminal-ipad")
if not all(terminal_host["checks"].values()) or not all(terminal_ipad["checks"].values()):
    raise SystemExit("Incomplete button-path checks")
host = result("duplex-host")
pad = result("duplex-ipad")
termination = result("duplex-termination")
automatic = result("duplex-onetouch")
watch = result("duplex-guard")
gain = result("duplex-gain")
pairing = result("pairing-upgrade")
historical = {"cases": []}
ipad_pairs = result("pairing-ipad")
if not all(pairing["checks"].values()) or not all(ipad_pairs["checks"].values()):
    raise SystemExit("Pairing verification failed")
mixed = []
if len(automatic["checks"]) < 51 or not all(automatic["checks"].values()) or automatic["max_captures"] != 1:
    raise SystemExit("one-touch checks incomplete")
if len(watch["checks"]) < 9 or not all(watch["checks"].values()):
    raise SystemExit("process guard checks incomplete")
if not all(host[key] for key in ("auto_headphone_pause", "auto_input_restored_during_pause",
                                 "auto_reacquired_after_pause", "auto_local_on_stop", "remote_pause_visible")):
    raise SystemExit("receiver did not restore")
for mode in ("speaker_pause", "headset_pause"):
    pause = pad[mode + "_checks"]
    if len(pause) < 10 or not all(pause.values()) or pad[mode + "_reply_delta"] != 0:
        raise SystemExit("Pause evidence incomplete for " + mode)
if len(pad["lifecycle"]) < 59 or not all(pad["lifecycle"].values()):
    raise SystemExit("Lifecycle checks incomplete")
data = {
    "passed": True,
    "scope": "loopback, offline synthesis and manual rendering, iPad mini 6 simulator",
    "build": "0.6.0 (Mac 17, iPad 17)",
    "mac_build": 17, "ipad_build": 17, "history_checks": history,
    "system_audio_checks": len(system_audio["checks"]),
    "terminal_button_checks": len(terminal_host["checks"]) + len(terminal_ipad["checks"]),
    "button_stops_with_original_simulated_input": terminal_host["restorations"],
    "simulated_input_and_output_release_sessions": terminal_host["restored_at_disconnect"],
    "simulated_explicit_stop_sessions": terminal_host["stopped_sessions"],
    "terminal_sessions_including_reconnect": terminal_host["sessions"],
    "process_input_is_simulated": True, "physical_playback_silence_verified": False,
    "pairing_checks_mac": len(pairing["checks"]),
    "pairing_checks_ipad": len(ipad_pairs["checks"]),
    "reproductions": sum(len(record["cases"]) for record in historical["cases"]),
    "production_keychain_used_in_tests": False, "original_pair_recovery_verified_on_device": False,
    "physical_5g_uu_and_audio_verified": False,
    "apple_hardware_aec_measured": room["apple_hardware_aec_measured"],
    "lifecycle_checks": len(pad["lifecycle"]),
    "one_touch_checks": len(automatic["checks"]),
    "mixed_version_calls": len(mixed),
    "input_guard_checks": len(watch["checks"]),
    "physical_airpods_tested": False, "douyin_tested": False, "hardware_input_changed": False,
    "headphone_gain": gain,
    "authenticated_connections": automatic["handshakes"],
    "pending_connections_after_stops": automatic["pending_after_stops"],
    "auto_input_on_audio": automatic["checks"]["one_action_starts_both"],
    "auto_preserved_manual_override": automatic["checks"]["never_override_manual_external"],
    "auto_restored_on_crash_with_mock_hardware": watch["checks"]["crash"],
    "speaker_pause_reply_delta": pad["speaker_pause_reply_delta"],
    "headset_pause_reply_delta": pad["headset_pause_reply_delta"],
    "interruption_muted": pad["interruption_no_audio"] and host["remote_pause_visible"],
    "interruption_resumed": pad["interruption_resumed"],
    "speaker_resume_ms": pad["interruption_resume_ms"],
    "headset_resume_ms": pad["headset_resume_ms"],
    "automatic_headset_resume": pad["headset_auto_resume"] and host["auto_reacquired_after_pause"],
    "automatic_restore_during_interruption": host["auto_input_restored_during_pause"],
    "automatic_restore_on_stop": host["auto_local_on_stop"],
    "headphone_trim_applied": pad["headphone_gain_selected"],
    "startup_with_engine_stop_recovered": pad["startup_recovered"],
    "startup_until_duplex_test_signal_ms": pad["initial_repair_ms"],
    "live_graph_repair_ms": pad["live_graph_repair_ms"],
    "repair_kept_connection": pad["recovered_same_wire"],
    "gated_during_repair": pad["media_gated_while_repairing"],
    "ignored_old_notifications": pad["only_current_engine_notification"],
    "classified_engine_stop_same_route": pad["identified_stopped_graph"],
    "pre_stop_diagnostics_preserved": pad["kept_pre_stop_state"],
    "independent_call_diagnostics": pad["route_cause_visible"] and termination["passed"],
    "previous_call_kept_on_relaunch": termination["idle_relaunch_preserved"],
    "hardware_voice_unit_verified": False,
    "system_audio_capture_verified": False,
    "first_start_speaker_default_no_audio_before_start": pad["speaker_default_start_idle"],
    "simulated_speaker_echo_blocks": pad["simulated_echo_blocks"],
    "corrected_echo_blocks": pad["corrected_echo_blocks"],
    "direct_erle_db": room["direct_erle_db"],
    "reflected_erle_db": room["reflected_erle_db"],
    "simultaneous_near_correlation": room["double_talk_near_correlation"],
    "unrelated_corrections": room["unrelated_corrections"],
    "independent_speech_cases": len(holdout),
    "min_direct_db": min(case["direct_db"] for case in holdout),
    "min_two_path_db": min(case["two_path_db"] for case in holdout),
    "min_double_talk_corr": min(case["double_talk_corr"] for case in holdout),
    "min_user_only_corr": min(case["user_only_corr"] for case in holdout),
    "max_unrelated_blocks_changed": max(case["unrelated_blocks_changed"] for case in holdout),
    "headphone_corrections": room["headphone_corrections"],
    "headphones_ok": pad["headphones_ok"] and host["headset_status_on_mac"],
    "mic_continued_while_return_off": host["mic_continued_while_return_off"],
    "no_inherited_return_authorization": host["new_session_did_not_inherit_consent"],
    "queue_flushed_on_disconnect": pad["queue_flushed_on_disconnect"],
    "mac_waits_without_capture": host["mac_armed_without_capture_while_off"],
    "loopback_probe_count": host["reports"],
    "loopback_rtt_ms_p50": host["loopback_rtt_ms_p50"],
    "loopback_rtt_ms_p95": host["loopback_rtt_ms_p95"],
    "playout_queue_ms_p50": host["playout_queue_ms_p50"],
    "playout_queue_ms_p95": host["playout_queue_ms_p95"],
    "synthetic_reply_offset_ms": speech["reply_sample_offset_ms"],
    "synthetic_uplink_offset_ms": speech["mic_sample_offset_ms"],
    "pairing_url_checks": checks("build/duplex-links.log"),
    "pairing_presentation_checks": checks("build/duplex-presentation.log"),
    "duplex_checks": result("duplex-unit")["passed_count"],
    "mac_layout_checks": len(brand["checks"]),
    "wrong_key_rejected": transport["wrong_key_rejected"],
    "simulated_impaired_downlink": impaired,
    "simulated_jitter_downlink": jitter,
    "encrypted_stop_frames": transport["encrypted_stops_received"],
    "silent_assistant_downlink_packets": speech["solo_downlink_packets"],
    "silent_assistant_headphone_samples": speech["solo_silent_headphone_samples"],
    "mic_to_mac": speech["mic_to_mac"],
    "mic_to_headphones": speech["mic_to_headphones"],
    "reply_to_headphones": speech["reply_to_headphones"],
    "reply_to_mac_input": speech["reply_to_mac_input"],
    "detected_delayed_monitor": speech["detected_delayed_monitor"],
    "playout_underruns": speech["playout_underruns"],
    "background_seconds": pad["background_seconds"],
    "background_blocks": pad["background_blocks"],
    "background_reply_blocks": pad["background_reply_blocks"],
    "render_errors": pad["render_errors"],
    "no_capture_before_start": host["no_capture_before_user_start"],
    "simulated_menu_switch": host["menu_saw_uplink_and_switched"],
    "simulated_menu_recovery": host["menu_offered_restore_and_restored"],
    "reconnected": host["reconnected"] and pad["reconnected"],
    "no_audio_after_stop": pad["no_audio_after_stop"],
    "route_loss_stopped": pad["route_loss_stopped"],
}
data["check_count"] = sum(data[key] for key in ("pairing_url_checks", "pairing_presentation_checks",
    "duplex_checks", "mac_layout_checks", "lifecycle_checks", "one_touch_checks", "input_guard_checks", "mixed_version_calls",
    "pairing_checks_mac", "pairing_checks_ipad", "system_audio_checks", "terminal_button_checks"))
(root / "duplex-report.json").write_text(json.dumps(data, indent=2) + "\n")
print("Offline verification passed. See artifacts/duplex-report.json.")
PY
