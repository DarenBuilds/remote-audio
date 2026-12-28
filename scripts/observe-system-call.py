#!/usr/bin/env python3
"""On-site, owner-coordinated acceptance only. No recording, network or device writes."""
import argparse
from datetime import datetime
from hashlib import sha256
import json
import os
from pathlib import Path
import runpy
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
REVIEW = ROOT / "build/RemoteAudio17/DeviceReview"
OBSERVER = REVIEW / "observe-routes"
ANALYSIS = runpy.run_path(str(ROOT / "scripts/check-duplex-session.py"))
STATES = set("manual waiting preparing awaitingAssistant routed played checkingInput paused inputConflict outputFailure noInput inputFailure manualChange".split())
ROUTES = set("remote original idle other unknown".split())
BINDINGS = set("systemMix none".split())


def restore_proof(x):
    route = x["_hal"]
    return bool(not x.get("connected") and not x.get("input_owned") and
                not x.get("tap_started") and not x.get("system_output_active") and
                x.get("assistant_local_release_confirmed") and
                route["same_input"] and route["same_output"] and route["same_alerts"] and
                route["input"] != "remote" and not route["counters"].get("writer_to_remote"))


def remote_proof(x):
    route = x["_hal"]
    n = route["counters"]
    return bool(x.get("connected") and x.get("system_scope_authorized") and x.get("input_owned") and
                x.get("system_output_active") and x.get("system_remote_playback_ready") and
                x.get("assistant_output_binding") == "systemMix" and x.get("assistant_input") == "remote" and
                x.get("terminal_state") in ("routed", "played") and x.get("audio_confirmed") and
                route["known_clients"] and route.get("hardware_isolated") and
                route["input"] == "remote" and route["same_output"] and
                route["same_alerts"] and n.get("writer_to_remote", 0) >= 1 and n.get("remote_reader", 0) >= 1 and
                not any(n.get(field) for field in ("original_reader", "writer_to_local", "unresolved_input",
                                                  "unreadable", "extra_input_built-in", "extra_input_external")))


def session(values):
    online = [x for x in values if x["connected"]]
    after = [x for x in values if x["time"] > online[-1]["time"] and not x["connected"]]
    evidence = ANALYSIS["summarize"](values)
    restored = [x for x in after if restore_proof(x)]
    hardware = [x for x in online if remote_proof(x)]
    ready = [x for x in online if x.get("terminal_state") in ("routed", "played")]
    evidence.update(
        start=online[0]["time"], last_online=online[-1]["time"],
        end=after[0]["time"] if after else None,
        first_confirmed_release=restored[0]["time"] if restored else None,
        confirmed_after_disconnect=bool(restored),
        original_client_active_after_release=any(x["_hal"]["counters"].get("original_reader", 0) > 0 for x in restored),
        remote_only_reader_samples=len(hardware),
        hardware_confirmed_idle_for_nonremote_inputs=sum(bool(x["_hal"].get("hardware_isolated")) for x in ready),
        unknown_readers_checked_against_global_hardware=sum(x["_hal"]["counters"].get("empty_list_checked",0)>0 for x in hardware),
        active_assistant_remote_samples=sum(x["_hal"]["counters"].get("remote_assistant", 0) > 0 for x in hardware),
        remote_with_recent_voice_samples=sum(bool(x.get("recent_input_signal")) for x in hardware),
        original_reader_while_ready=sum(x["_hal"]["counters"].get("original_reader", 0) > 0 for x in ready),
        mac_playback_while_routed_by_class={role: sum(
            x["_hal"]["counters"].get("player_" + role, 0) > 0 for x in ready) for role in ("assistant", "other", "os")},
        states=sorted({x["terminal_state"] for x in online if x.get("terminal_state") in STATES}),
        failures=sorted({x["terminal_last_failure"] for x in values if x.get("terminal_last_failure") in STATES}),
        input_routes=sorted({x["assistant_input"] for x in online if x.get("assistant_input") in ROUTES}),
        bindings=sorted({x["assistant_output_binding"] for x in online if x.get("assistant_output_binding") in BINDINGS}),
        ready_samples=len(ready), recent_voice=any(x.get("recent_input_signal") for x in online),
        remote_played=any(x.get("remote_playout_confirmed") for x in online),
        stopped=bool(after), human_check_required=True)
    for field in ("audio_frames", "return_frames", "output_drops", "rendered_samples"):
        evidence[field + "_max"] = max(x.get(field, 0) for x in online)
    return evidence


def collect(seconds):
    os.umask(0o077)
    manifest = REVIEW / "observe-routes.sha256"
    if sha256(OBSERVER.read_bytes()).hexdigest() != manifest.read_text().split()[0]:
        raise SystemExit("Unexpected observer. Build and check the read-only observer first.")
    begin = time.monotonic()
    start = time.time()
    destination = REVIEW / ("Live-" + datetime.now().strftime("%Y%m%d-%H%M%S"))
    destination.mkdir(mode=0o700)
    print("Passive check", destination.relative_to(ROOT), flush=True)

    def record(name, value):
        path = destination / (name + ".json")
        temp = path.with_suffix(".tmp")
        temp.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")
        temp.replace(path)

    values, routes, state = [], [], None

    def report():
        if not values:
            return
        ids = sorted({int(s["connections"]) for s in values if s["connected"]})
        for i in ids:
            record("session-" + str(i), session([s for s in values if s["connections"] == i]))
        record("summary", dict(build=17, read_only=True, recordings=0, samples=len(values),
                               calls=len(ids), last_connected=values[-1]["connected"],
                               output_unchanged=all(s["state"]["same_output"] for s in routes),
                               alerts_unchanged=all(s["state"]["same_alerts"] for s in routes),
                               human_check_required=True, baseline_before_call=routes[0]["state"]["input"] != "remote"))

    with subprocess.Popen([str(OBSERVER)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as probe:
        try:
            while time.monotonic() - begin < seconds and not (destination / "end").exists():
                probe.stdin.write("state\n")
                probe.stdin.flush()
                r = json.loads(probe.stdout.readline())
                if not routes or r != routes[-1]["state"]:
                    routes.append({"time":time.time(), "state":r})
                    record("hardware", {"read_only":True, "changes":routes})
                    if len(routes) == 1:
                        print("Baseline", r, flush=True)
                try:
                    x = json.loads(ANALYSIS["REPORT"].read_bytes())
                except (OSError, ValueError):
                    x = {}
                if (x.get("build") == "17" and start - 1.2 <= x.get("time", 0) <= time.time() + 1 and
                        (not values or x["time"] > values[-1]["time"])):
                    x["_hal"] = r
                    values.append(x)
                    event = (x["connections"], x["connected"], x.get("input_owned"), x.get("system_output_active"),
                             x.get("remote_playout_confirmed"), x.get("assistant_local_release_confirmed"),
                             x["terminal_state"] if x.get("terminal_state") in STATES else None,
                             x["terminal_last_failure"] if x.get("terminal_last_failure") in STATES else None,
                             x["assistant_input"] if x.get("assistant_input") in ROUTES else None)
                    if event != state:
                        print(datetime.now().strftime("%H%M%S"), event, r, flush=True)
                        state = event
                    report()
                time.sleep(.16 if r["input"] == "remote" else .35)
        finally:
            probe.stdin.close()
            probe.wait(timeout=6)
            report()
    print("Observed", len(values), "samples,", len(routes), "route snapshots. No audio recorded.")


def test():
    original = dict(input="built-in", same_input=True, same_output=True, same_alerts=True,
                    known_clients=True, counters={"original_reader":1})
    using = dict(original, input="remote", hardware_isolated=True, same_input=False, counters={"remote_reader":1, "writer_to_remote":1})
    stop = dict(_hal=original, connected=False, input_owned=False, tap_started=False,
                system_output_active=False, assistant_local_release_confirmed=True, time=20)
    start = dict(_hal=using, connected=True, input_owned=True, tap_started=True, system_output_active=True,
                 system_scope_authorized=True, system_remote_playback_ready=True, assistant_output_binding="systemMix",
                 assistant_input="remote", terminal_state="routed", audio_confirmed=True, time=5)
    assert remote_proof(start) and not remote_proof(stop)
    assert restore_proof(stop) and not restore_proof(start)
    for key in ("original_reader", "writer_to_local", "unresolved_input", "extra_input_built-in", "unreadable"):
        assert not remote_proof(dict(start, _hal=dict(using, counters=dict(using["counters"], **{key:1}))))
    for key in ("same_input", "same_output", "same_alerts"):
        assert not restore_proof(dict(stop, _hal=dict(original, **{key:False})))
    assert not restore_proof(dict(stop, assistant_local_release_confirmed=False))
    assert not restore_proof(dict(stop, tap_started=True))
    assert not remote_proof(dict(start, _hal=dict(using, hardware_isolated=False)))
    assert not remote_proof(dict(start, assistant_input="idle"))
    assert not remote_proof(dict(start, _hal=dict(using, counters={})))
    assert session([start, stop])["confirmed_after_disconnect"]
    assert not session([stop, dict(start, time=25)])["confirmed_after_disconnect"]
    print("PASS: independent device checks reject partial restoration, physical readers and missing input clients")


if __name__ == "__main__":
    cli = argparse.ArgumentParser()
    modes = cli.add_mutually_exclusive_group(required=True)
    modes.add_argument("--self-test", action="store_true")
    modes.add_argument("--seconds", type=int, help="Only during a coordinated test. 10 to 600 seconds.")
    args = cli.parse_args()
    if args.self_test:
        test()
    elif 10 <= args.seconds <= 600:
        collect(args.seconds)
    else:
        cli.error("Expected a 10 to 600 second test")
