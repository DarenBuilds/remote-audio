#!/usr/bin/env python3
"""Dedicated, ephemeral iPad mini simulator. Never address a real device."""
from pathlib import Path
import json
import os
import sys
import plistlib
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
os.chdir(ROOT)
APP = "org.example.remoteaudio.simfixture"
ART = ROOT / "artifacts"
ART.mkdir(exist_ok=True)
BUILD = ROOT / "build"
HOST = BUILD / "RemoteAudio17/duplex-host"
PRODUCTS = BUILD / "RemoteAudio17/FixtureProducts/Build/Products/Debug-iphonesimulator"
FIXTURE = PRODUCTS / "FixturePad.app"
LEGACY = PRODUCTS / "LegacyPad.app"
SIM_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPad-mini-6th-generation"


def sim(*args, timeout=90, check=True):
    result = subprocess.run(["xcrun", "simctl", *map(str, args)], timeout=timeout,
                            capture_output=True, text=True, check=False)
    if check and result.returncode:
        raise RuntimeError(f"simctl {args[0]} failed: {result.stderr.strip()}")
    return result.stdout.strip()


def main():
    if not HOST.is_file() or not FIXTURE.is_dir() or not LEGACY.is_dir():
        raise SystemExit("先运行 scripts/build-duplex-fixtures.sh")
    runtimes = json.loads(sim("list", "runtimes", "--json"))["runtimes"]
    runtime = max((r for r in runtimes if r.get("isAvailable") and ".iOS-" in r["identifier"]),
                  key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"]
    label = "RemoteAudio-Offline-" + uuid.uuid4().hex[:10]
    device = sim("create", label, SIM_TYPE, runtime)
    uuid.UUID(device)
    print("Dedicated iPad mini 6 simulator", runtime, flush=True)
    host = None
    log = (BUILD / "duplex-host.log").open("w")
    state_path = None
    try:
        sim("boot", device)
        sim("bootstatus", device, "-b", timeout=210)
        product = BUILD / "RemoteAudio17/Simulator/Build/Products/Debug-iphonesimulator/Remote Audio.app"
        if not product.is_dir():
            raise RuntimeError("先运行 scripts/build-duplex.sh sim")
        real_id = "org.example.remoteaudio.phone"
        sim("install", device, product)
        sim("launch", device, real_id)
        real_data = Path(sim("get_app_container", device, real_id, "data")) / "Documents/diagnostics.json"
        until = time.monotonic() + 18
        while not real_data.exists() and time.monotonic() < until:
            time.sleep(0.2)
        diag = json.loads(real_data.read_text())
        if diag.get("build") != "17" or diag.get("playback_wanted") is not True or diag.get("peer_ready"):
            raise RuntimeError("Wrong version or default call switch")
        if diag.get("wire") or diag.get("sending") or diag.get("return_decoded") or diag["status"] != "未连接":
            raise RuntimeError("Product did not launch idle")
        sim("io", device, "screenshot", ART / "duplex-ipad-idle.png")
        sim("terminate", device, real_id)
        print("PASS: standalone simulator product starts idle, no wire or audio", flush=True)
        def run_stage(bundle, flag, name):
            sim("install", device, bundle)
            data = Path(sim("get_app_container", device, APP, "data"))
            summary = data / "Documents" / (name + ".json")
            if summary.exists():
                raise RuntimeError("Unexpected stale fixture result")
            sim("launch", device, APP, flag)
            deadline = time.monotonic() + 26
            while not summary.exists() and time.monotonic() < deadline:
                time.sleep(0.15)
            if not summary.exists():
                raise RuntimeError("Fixture did not finish " + name)
            result = json.loads(summary.read_text())
            # Give the historical app a normal background transition and
            # verify its one real pairing preference has reached the container.
            sim("launch", device, "com.apple.Preferences")
            if name == "simulator-seed":
                saved = data / "Library" / "Preferences" / (APP + ".plist")
                deadline = time.monotonic() + 12
                while time.monotonic() < deadline:
                    values = plistlib.loads(saved.read_bytes()) if saved.exists() else {}
                    if "RemoteMic.pairingAcknowledgedKey" in values:
                        break
                    time.sleep(0.15)
                else:
                    raise RuntimeError("Historical acknowledgement not durable")
            sim("terminate", device, APP)
            print("Simulator", name, result.get("status", result.get("statuses")), flush=True)
            if not result["passed"]:
                print("Failure", [k for k, v in result.get("checks", {}).items() if not v])
                raise RuntimeError("Simulator check failed: " + name)
            return result

        seed = run_stage(LEGACY, "--seed-isolated", "simulator-seed")
        pairing = run_stage(FIXTURE, "--synthetic-pairing", "pairing-check")
        # Force controlled exits without a background grace period, then
        # re-open the same install. No real account, device, or microphone.
        container = Path(sim("get_app_container", device, APP, "data"))
        for phase in (1, 2, 3):
            result_file = container / "Documents" / f"cold-{phase}.json"
            if result_file.exists():
                raise RuntimeError("Unexpected stale cold-start result")
            sim("launch", device, APP, f"--cold-{phase}")
            deadline = time.monotonic() + 20
            while not result_file.exists() and time.monotonic() < deadline:
                time.sleep(0.025)
            sim("terminate", device, APP)
            evidence = json.loads(result_file.read_text())
            rejected = [key for key, passed in evidence["checks"].items() if not passed]
            if not evidence["passed"] or rejected:
                raise RuntimeError(f"Cold start {phase} failed: {rejected}")
            pairing["checks"].update({f"cold_{phase}_{key}": value for key, value in evidence["checks"].items()})
            print("PASS simulator immediate exit and relaunch", phase, flush=True)
        reverted = run_stage(LEGACY, "--verify-isolated", "simulator-revert")
        pairing["checks"].update({f"reverted_{key}": value for key, value in reverted["checks"].items()})
        pairing["checks"]["legacy_fixture_seed"] = seed["passed"]
        pairing["checks"]["legacy_reinstall_reads_intact_original"] = reverted["passed"]
        pairing["fixture_update_path"] = [11, 17, 11]
        print("Simulator pairing checks", len(pairing["checks"]), "passed", flush=True)
        (ART / "pairing-ipad.json").write_text(json.dumps(pairing, indent=2) + "\n")
        if "--pairing-only" in sys.argv:
            return
        sim("install", device, FIXTURE)
        data = Path(sim("get_app_container", device, APP, "data"))
        terminal = data / "Documents" / "terminal-button.json"
        host = subprocess.Popen([str(HOST), "--terminal"], stdout=log, stderr=subprocess.STDOUT)
        sim("launch", device, APP, "--terminal")
        until = time.monotonic() + 45
        while time.monotonic() < until and not terminal.exists():
            if host.poll() not in (None, 0):
                output = ART / "duplex-terminal-mac.json"
                details = json.loads(output.read_bytes()) if output.exists() else {}
                raise RuntimeError(f"Terminal host failed: {details}")
            time.sleep(0.10)
        if not terminal.is_file():
            raise RuntimeError("Terminal simulator timed out")
        button = json.loads(terminal.read_bytes())
        (ART / "duplex-terminal-ipad.json").write_bytes(terminal.read_bytes())
        sim("terminate", device, APP)
        if not button["passed"]:
            raise RuntimeError(f"Terminal button failed: {button}")
        code = host.wait(timeout=6)
        controlled = json.loads((ART / "duplex-terminal-mac.json").read_bytes())
        if code or not controlled["passed"]:
            raise RuntimeError(f"Terminal host failed: {controlled}")
        print("PASS: button start/stop x2, authenticated reconnect, restored at all three releases,",
              "gap observed:", controlled["observed_idle_before_reconnect"], flush=True)
        if "--terminal-only" in sys.argv:
            return
        state_path = data / "Documents" / "scenario.json"
        host = subprocess.Popen([str(HOST)], stdout=log, stderr=subprocess.STDOUT)
        sim("launch", device, APP)
        started = time.monotonic()
        phase = None
        state = {}
        headphone_seen = False
        while time.monotonic() - started < 135:
            if state_path.is_file():
                state = json.loads(state_path.read_text())
                if state.get("headphone_gain_selected") and state.get("receiving") and not headphone_seen and state["phase"] == "new_session":
                    sim("io", device, "screenshot", ART / "duplex-ipad-headphones.png")
                    headphone_seen = True
                if phase != state["phase"]:
                    phase = state["phase"]
                    print("iPad", phase, flush=True)
                    if phase == "background_ready":
                        sim("io", device, "screenshot", ART / "duplex-ipad.png")
                        sim("launch", device, "com.apple.Preferences")
                    elif phase == "other_media":
                        time.sleep(0.55)
                        sim("io", device, "screenshot", ART / "duplex-ipad-paused.png")
                    elif phase == "background_seen":
                        sim("launch", device, APP)
                    elif phase in {"failed", "complete"}:
                        break
            if host.poll() not in (0, None):
                raise RuntimeError("Host exited before the iPad finished")
            time.sleep(0.15)
        failures = [k for k, v in state.get("lifecycle", {}).items() if not v]
        print("Lifecycle checks", len(state.get("lifecycle", {})), "failed", failures, flush=True)
        if not state.get("passed") or not headphone_seen:
            raise RuntimeError(f"Simulated iPad failed: {state}")
        # Only the disposable simulator is read. Exercise the same summary
        # entry point used for a deliberately supplied build 17 device report.
        diag_path = state_path.parent / "diagnostics.json"
        evidence = json.loads(subprocess.check_output([
            "python3", "scripts/check-duplex-session.py", "--ipad-diagnostic", str(diag_path)
        ]))
        if (not evidence["supported"] or evidence["stop"] != "音频设备被断开" or
                not evidence["before_stop"].get("running") or evidence["transport_reconnects"] != 0):
            raise RuntimeError("Pre-stop diagnostic evidence missing")
        # Relaunch the real simulator product against the just-produced
        # synthetic failure report. Its idle timer must not erase evidence.
        # Both data containers belong to this fresh simulator UUID.
        saved = diag_path.read_bytes()
        real_data.write_bytes(saved)
        sim("launch", device, real_id)
        time.sleep(2.5)
        if real_data.read_bytes() != saved:
            raise RuntimeError("Idle relaunch overwrote the last call failure")
        sim("terminate", device, real_id)
        print("PASS: idle product relaunch kept the simulated pre-stop record", flush=True)
        (ART / "duplex-termination.json").write_text(json.dumps(
            {"passed": True, "simulator": True, "idle_relaunch_preserved": True, "result": evidence},
            ensure_ascii=False, indent=2) + "\n")
        if host.wait(timeout=6):
            raise RuntimeError("Host failed")
        host_state = json.loads((ART / "duplex-host.json").read_text())
        if not host_state["passed"]:
            raise RuntimeError(f"Host failed: {host_state}")
        print("PASS: iPad offline engine, real DTLS, host offline renderer, stop and reconnect")
    finally:
        if state_path and state_path.is_file():
            (ART / "duplex-ipad.json").write_bytes(state_path.read_bytes())
        if host and host.poll() is None:
            host.terminate()
            try:
                host.wait(timeout=4)
            except subprocess.TimeoutExpired:
                host.kill()
                host.wait()
        log.close()
        # This UUID was created above for this invocation only.
        sim("shutdown", device, check=False)
        sim("delete", device, check=False)


if __name__ == "__main__":
    main()
