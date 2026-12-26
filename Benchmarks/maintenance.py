"""Interleave foreground compaction under simultaneous reader/writer load on one macOS host."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import statistics
import subprocess


def output(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


parser = argparse.ArgumentParser()
parser.add_argument("--workspace", type=Path, required=True)
parser.add_argument("--output", type=Path, required=True)
parser.add_argument("--rounds", type=int, default=6)
args = parser.parse_args()
if args.rounds not in (4, 6, 8, 10, 12):
    parser.error("Choose 4, 6, 8, 10 or 12 balanced rounds")
workspace = args.workspace.resolve()
workspace.mkdir(parents=True, exist_ok=False)
root = Path(__file__).resolve().parents[1]
baseline = "b1fb1437e2766dbf838741cbd1b30b03597198d8"
candidate = output("git", "rev-parse", "HEAD", cwd=root)
probe = (root / "Sources/StrataTool/MaintenanceBenchmark.swift").read_bytes()
revisions = {"0.4.1": baseline, "candidate": candidate}
binaries = {}
for name, revision in revisions.items():
    checkout = workspace / name
    subprocess.run(["git", "clone", "--quiet", "--no-hardlinks", root, checkout], check=True)
    subprocess.run(["git", "checkout", "--quiet", "--detach", revision], cwd=checkout, check=True)
    tools = checkout / "Sources/StrataTool"
    (tools / "MaintenanceBenchmark.swift").write_bytes(probe)
    (tools / "main.swift").write_text("""
import Foundation
let result = try runMaintenanceBenchmark(directory: URL(fileURLWithPath: CommandLine.arguments[1]))
print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
""")
    cmd = ["swift", "build", "-c", "release", "--product", "strata-tool"]
    if name == "0.4.1":
        cmd.extend(["-Xswiftc", "-DSTRATA_BASELINE"])
    subprocess.run(cmd, cwd=checkout, check=True)
    binaries[name] = checkout / ".build/release/strata-tool"


def run(label, trial):
    return json.loads(output(binaries[label], workspace / f"data-{trial}-{label}"))


for label in revisions:
    run(label, "warmup")
raw = []
for n in range(args.rounds):
    order = list(revisions) if n % 2 == 0 else list(reversed(revisions))
    for index, label in enumerate(order):
        raw.append({"round": n + 1, "revision": label, "order": index, "sample": run(label, n)})
        print(n + 1, label, "finished", flush=True)
summary = {}
for label in revisions:
    rows = [r["sample"] for r in raw if r["revision"] == label]
    medians = {k: statistics.median(r[k] for r in rows)
               for k in ("captureMicros", "buildMicros", "publishAndCleanupMicros")}
    for kind in ["reads", "writes"]:
        for key in ("requests", "p50Micros", "p95Micros", "p99Micros", "maximumMicros"):
            medians[kind + "." + key] = statistics.median(r[kind][key] for r in rows)
    summary[label] = medians

report = {
    "revisions": revisions, "sourceSHA256": hashlib.sha256(probe).hexdigest(),
    "platform": platform.platform(), "hardware": output("sysctl", "hw.model", "hw.ncpu", "hw.memsize"),
    "swift": output("swift", "--version"), "rounds": args.rounds, "warmupRounds": 1,
    "medianOfRounds": summary, "raw": raw,
    "notes": [
        "Same probe and Release compiler, fresh directory for each trial. Durability is synchronized.",
        "One reader and one writer run after capture until publication and cleanup, not during capture.",
        "Percentiles are nearest-rank within a round, then medians across rounds. Request counts vary.",
        "Delta traffic can extend past the last callback. Reopen verifies the final acknowledged delta.",
        "Byte counts are active log lengths. No filesystem free-space or power-loss claim."
    ]
}
args.output.write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps(summary, indent=2))
