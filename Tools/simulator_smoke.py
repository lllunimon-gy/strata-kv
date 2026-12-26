#!/usr/bin/env python3
"""Run from the repository root after the Debug simulator build. Uses a disposable device."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import time
import uuid

APP = Path("DerivedData/Build/Products/Debug-iphonesimulator/StrataExample.app")
BUNDLE = "dev.gy.strata.example"
OUTPUT = Path("artifacts")


def sim(*args, env=None):
    return subprocess.run(["xcrun", "simctl", *args], check=True, stdout=subprocess.PIPE,
                          text=True, env=env, timeout=240).stdout.strip()


def device():
    devices = json.loads(sim("list", "devices", "available", "--json"))["devices"]
    candidates = []
    for runtime, rows in devices.items():
        if ".iOS-" not in runtime:
            continue
        version = tuple(map(int, re.findall(r"\d+", runtime.split(".iOS-")[-1])))
        for row in rows:
            if row["name"].startswith("iPhone") and row.get("deviceTypeIdentifier"):
                candidates.append((version, row["name"].endswith(" Pro"), row["name"],
                                   row["deviceTypeIdentifier"], runtime))
    if not candidates:
        raise RuntimeError("Install an iOS Simulator runtime with an available iPhone")
    _, _, name, model, runtime = max(candidates)
    print("Simulator", name, runtime, flush=True)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        # Use a pre-provisioned device only on the ephemeral CI host.
        return next(row["udid"] for row in devices[runtime] if row["name"] == name)
    return sim("create", "Strata-" + uuid.uuid4().hex[:8], model, runtime)


def check_manifests():
    manifests = list(APP.glob("*.bundle/PrivacyInfo.xcprivacy"))
    if not manifests:
        raise AssertionError("Package privacy manifest missing from app")
    if False:
        manifests.append(APP / "PrivacyInfo.xcprivacy")
    for path in manifests:
        info = plistlib.loads(path.read_bytes())
        if info["NSPrivacyTracking"] or info["NSPrivacyCollectedDataTypes"]:
            raise AssertionError(f"Unexpected data use in {path}")
        reasons = {code for api in info["NSPrivacyAccessedAPITypes"]
                   for code in api["NSPrivacyAccessedAPITypeReasons"]}
        if "C617.1" not in reasons:
            raise AssertionError(f"Missing expected declaration in {path}")


def launch(udid, stage):
    sim("launch", udid, BUNDLE, env=dict(os.environ, SIMCTL_CHILD_STRATA_SMOKE=stage))
    container = Path(sim("get_app_container", udid, BUNDLE, "data"))
    marker = container / "Library" / "Caches" / f"strata-{stage}.json"
    deadline = time.monotonic() + 45
    while not marker.exists() and time.monotonic() < deadline:
        time.sleep(0.25)
    # Give the view time to render before capturing evidence.
    time.sleep(2)
    sim("io", udid, "screenshot", str(OUTPUT / f"strata-{stage}.png"))
    if not marker.exists():
        raise RuntimeError(f"{stage} failed to finish")
    raw = marker.read_bytes()
    (OUTPUT / marker.name).write_bytes(raw)
    result = json.loads(raw)
    if result.get("error") or result.get("stage") != stage:
        raise AssertionError(result)
    print(stage, result, flush=True)
    return result


def verify(seed, reopened):
    assert seed["seeded"] is True and seed["visible"] == 128 and seed["expired"] == 1, seed
    assert seed["logBytes"] > seed["projected"] and seed["saving"] == seed["logBytes"] - seed["projected"], seed
    assert reopened["logBytes"] == seed["projected"] and reopened["expired"] == 0, reopened
    assert reopened["verified"] == 128 and reopened["visible"] == 128, reopened
    assert reopened["performed"] and reopened["skipped"] and reopened["saving"] == 0, reopened
    assert reopened["segments"] == 2, reopened


def main():
    check_manifests()
    OUTPUT.mkdir(exist_ok=True)
    udid = device()
    try:
        sim("boot", udid)
        subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, timeout=480)
        sim("status_bar", udid, "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100")
        sim("install", udid, str(APP))
        seed = launch(udid, "seed")
        sim("terminate", udid, BUNDLE)
        reopened = launch(udid, "reopen")
        verify(seed, reopened)
        print("Strata relaunch: PASS")
    finally:
        if os.environ.get("GITHUB_ACTIONS") != "true":
            sim("delete", udid)


if __name__ == "__main__":
    main()
