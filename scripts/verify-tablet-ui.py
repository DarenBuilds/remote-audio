#!/usr/bin/env python3
"""UI automation in a new iPad mini simulator. No live apps or audio devices."""
from pathlib import Path
from importlib.util import spec_from_file_location, module_from_spec
import json
import os
import shutil
import subprocess
import struct
import time
import uuid

root = Path(__file__).resolve().parents[1]
os.chdir(root)
module = spec_from_file_location("fixture", root / "scripts/verify-duplex-simulator.py")
fixture = module_from_spec(module)
module.loader.exec_module(fixture)
sim = fixture.sim
work = root / "build/RemoteAudio17"
work.mkdir(exist_ok=True, parents=True)
out = work / ("UI-" + uuid.uuid4().hex[:10])
out.mkdir()
report = root / "artifacts/ui-tablet-host.json"
result = out / "Tablet.xcresult"


def run(stage, command, timeout):
    log = out / (stage + ".log")
    with log.open("w") as dst:
        completed = subprocess.run(command, stdout=dst, stderr=subprocess.STDOUT, timeout=timeout)
    if completed.returncode != 0:
        for line in log.read_text().splitlines():
            if any(x in line for x in ("error:", "failed (", "TEST FAILED", "Failed to")):
                print(line.replace(str(root), ".")[:440])
        raise RuntimeError(stage + " failed, see " + str(log.relative_to(root)))


def image_size(path):
    """XCTest can store a wide screen with EXIF orientation on a portrait sensor."""
    raw = path.read_bytes()
    if raw[:8] != b"\x89PNG\r\n\x1a\n":
        raise RuntimeError("Unexpected screenshot format")
    width, height = struct.unpack_from(">II", raw, 16)
    offset = 8
    while offset < len(raw):
        length, kind = struct.unpack_from(">I4s", raw, offset)
        if kind == b"eXIf":
            exif = raw[offset + 8:offset + 8 + length]
            endian = {b"II": "<", b"MM": ">"}[exif[:2]]
            first = struct.unpack_from(endian + "I", exif, 4)[0]
            for index in range(struct.unpack_from(endian + "H", exif, first)[0]):
                tag, fmt, count, value = struct.unpack_from(endian + "HHIH", exif, first + 2 + 12 * index)
                if (tag, fmt, count) == (0x112, 3, 1) and value in (5, 6, 7, 8):
                    return height, width
        offset += length + 12
    return width, height


def validate_export(out):
    controls = (out / "controls.log").read_text()
    data = json.loads(report.read_text())
    if "** TEST EXECUTE SUCCEEDED **" not in controls or "testControls]' passed" not in controls or not data["passed"] or not all(data["checks"].values()):
        raise RuntimeError("Missing simulator or loopback test result")
    dimensions = {}
    images = {}
    for case in json.loads((out / "screens/manifest.json").read_text()):
        for attachment in case["attachments"]:
            for name in ["ui-portrait", "ui-active", "ui-stopped", "ui-landscape"]:
                if attachment["suggestedHumanReadableName"].startswith(name):
                    path = out / "screens" / attachment["exportedFileName"]
                    w, h = image_size(path)
                    dimensions[name] = [w, h]
                    if (w > h) != (name == "ui-landscape") or min(w, h) < 600:
                        raise RuntimeError("Unexpected frame orientation or size " + name)
                    shutil.copyfile(path, root / "artifacts" / (name + ".png"))
                    images[name] = True
    if len(images) != 4:
        raise RuntimeError("Missing a UI screenshot")
    summary = dict(passed=True, simulator_only=True, physical_audio=False,
                   complete_flow=True, checks=data["checks"], screens=dimensions,
                   audits=["contrast", "hitRegion", "sufficientElementDescription", "textClipped", "trait"])
    (root / "artifacts/ui-tablet.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("PASS: pairing, version, toggle, start, bidirectional audio, stop, restore, rotation and accessibility")


def main():
    print("UI evidence:", out.relative_to(root), flush=True)
    run("fixtures", ["zsh", "scripts/build-duplex-fixtures.sh"], 290)
    runtimes = json.loads(sim("list", "runtimes", "--json"))["runtimes"]
    runtime = max((r for r in runtimes if r.get("isAvailable") and ".iOS-" in r["identifier"]),
                  key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"]
    device = sim("create", "RemoteAudio-UI-" + uuid.uuid4().hex[:10], fixture.SIM_TYPE, runtime)
    uuid.UUID(device)
    host = None
    try:
        sim("boot", device)
        sim("bootstatus", device, "-b", timeout=210)
        base = ["xcodebuild", "-project", str(work / "FixtureProject/PairingFixtures.xcodeproj"),
                "-scheme", "RemoteAudioUITests", "-configuration", "Debug",
                "-destination", "platform=iOS Simulator,id=" + device,
                "-derivedDataPath", str(work / "TabletProducts"), "-parallel-testing-enabled", "NO",
                "CODE_SIGN_IDENTITY=-", "DEVELOPMENT_TEAM="]
        run("prepare", base + ["build-for-testing"], 250)
        print("Testing the paired simulator UI and a loopback call", flush=True)
        started = time.time()
        with (out / "host.log").open("w") as log:
            host = subprocess.Popen([str(fixture.HOST), "--terminal", "--ui"], stdout=log, stderr=subprocess.STDOUT)
            run("controls", base + ["-resultBundlePath", str(result), "test-without-building"], 230)
            if host.wait(timeout=12) != 0:
                raise RuntimeError("The isolated Mac host did not restore the local route")
        data = json.loads(report.read_text())
        if report.stat().st_mtime < started or not data["passed"] or not all(data["checks"].values()):
            raise RuntimeError("Missing fresh verification on the host")
        run("export", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                       "--output-path", str(out / "screens")], 40)
        validate_export(out)
    finally:
        if host is not None and host.poll() is None:
            host.terminate()
            host.wait(timeout=12)
        sim("shutdown", device, check=False)
        sim("delete", device)


if __name__ == "__main__":
    main()
