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
parser.add_argument("--fixed-output", type=Path, help="Also compare 120,000 reads and 1,500 writes per trial")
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
let result = try runMaintenanceBenchmark(directory: URL(fileURLWithPath: CommandLine.arguments[1]),
                                         fixedRequests: CommandLine.arguments[2] == "fixed")
print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
""")
    cmd = ["swift", "build", "-c", "release", "--product", "strata-tool"]
    if name == "0.4.1":
        cmd.extend(["-Xswiftc", "-DSTRATA_BASELINE"])
    subprocess.run(cmd, cwd=checkout, check=True)
    binaries[name] = checkout / ".build/release/strata-tool"


def compare(mode, target):
    def run(label, trial):
        row = json.loads(output(binaries[label], workspace / f"{mode}-{trial}-{label}", mode))
        if row["fixedRequests"] != (mode == "fixed"):
            raise RuntimeError("Workload mode mismatch")
        if mode == "fixed" and (row["reads"]["requests"], row["writes"]["requests"]) != (120_000, 1_500):
            raise RuntimeError("Incomplete traffic")
        if not 0 < row["completionMicros"] <= row["workloadMicros"]:
            raise RuntimeError("Invalid traffic timing boundaries")
        return row

    for label in revisions:
        run(label, "warmup")
    raw = []
    for n in range(args.rounds):
        order = list(revisions) if n % 2 == 0 else list(reversed(revisions))
        for index, label in enumerate(order):
            raw.append({"round": n + 1, "revision": label, "order": index, "sample": run(label, n)})
            print(mode, n + 1, label, "finished", flush=True)
    summary = {}
    for label in revisions:
        rows = [r["sample"] for r in raw if r["revision"] == label]
        medians = {k: statistics.median(r[k] for r in rows)
                   for k in ("captureMicros", "buildMicros", "publishAndCleanupMicros", "completionMicros", "workloadMicros")}
        for kind in ["reads", "writes"]:
            for key in ("requests", "p50Micros", "p95Micros", "p99Micros", "maximumMicros"):
                medians[kind + "." + key] = statistics.median(r[kind][key] for r in rows)
        summary[label] = medians

    report = {
        "revisions": revisions, "sourceSHA256": hashlib.sha256(probe).hexdigest(), "traffic": mode,
        "platform": platform.platform(), "hardware": output("sysctl", "hw.model", "hw.ncpu", "hw.memsize"),
        "swift": output("swift", "--version"), "rounds": args.rounds, "warmupRounds": 1,
        "medianOfRounds": summary, "raw": raw,
        "notes": [
            "Same probe and Release compiler, fresh directory for each trial. Durability is synchronized.",
            ("Start traffic before capture. Complete 120,000 reads and 1,500 writes, even after publication."
             if mode == "fixed" else
             "Traffic after capture until publication and cleanup. Request counts vary across trials."),
            "completionMicros stops after compaction and both workers finish. It includes scheduling, not sorting.",
            "workloadMicros also includes sorting and computing latency percentiles. Both exclude seed and reopen.",
            "Nearest-rank percentiles within each round, then medians across rounds. No fixed arrival rate.",
            "Reopen verifies the latest acknowledged value of each touched delta key and the sequence.",
            "Byte counts are log lengths. No filesystem free-space or power-loss claim."
        ]
    }
    target.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(summary, indent=2))


compare("window", args.output)
if args.fixed_output:
    compare("fixed", args.fixed_output)
