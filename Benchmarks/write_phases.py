"""Isolate the ordinary writev + fsync path in two disposable clones.
Never instrument the library package shipped to clients.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import statistics
import subprocess


def read(*command, cwd=None):
    return subprocess.check_output(command, cwd=cwd, text=True).strip()


def instrument(text):
    edits = [
        ("    let mutex = NSLock()", """    let mutex = NSLock()
    public private(set) var probeAcquired: UInt64 = 0
    public private(set) var probeWriting: UInt64 = 0
    public private(set) var probeSyncing: UInt64 = 0
    public private(set) var probeSynced: UInt64 = 0"""),
        ("        try appendLocked(operations)", """        probeAcquired = DispatchTime.now().uptimeNanoseconds
        try appendLocked(operations)"""),
        ("                try file.append(frame)", """                probeWriting = DispatchTime.now().uptimeNanoseconds
                try file.append(frame)"""),
        ("                try file.sync(durability)", """                probeSyncing = DispatchTime.now().uptimeNanoseconds
                try file.sync(durability)
                probeSynced = DispatchTime.now().uptimeNanoseconds"""),
    ]
    for before, after in edits:
        if text.count(before) != 1:
            raise ValueError(f"Profiling point changed. Review the source near {before.strip()}")
        text = text.replace(before, after)
    return text


def build(root, workspace, name, revision, probe):
    dest = workspace / name
    subprocess.run(["git", "clone", "--quiet", "--no-hardlinks", root, dest], check=True)
    subprocess.run(["git", "checkout", "--quiet", "--detach", revision], cwd=dest, check=True)
    source = dest / "Sources/Strata/KVStore.swift"
    if source.is_symlink() or dest not in source.resolve().parents:
        raise ValueError("Invalid checkout")
    source.write_text(instrument(source.read_text(encoding="utf-8")), encoding="utf-8")
    tool = dest / "Sources/StrataTool"
    for swift in tool.glob("*.swift"):
        if dest not in swift.resolve().parents:
            raise ValueError("Unexpected source path")
        swift.unlink()
    (tool / "main.swift").write_bytes(probe)
    subprocess.run(["swift", "build", "-c", "release", "--product", "strata-tool"], cwd=dest, check=True)
    return dest / ".build/release/strata-tool"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--workspace", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=12, choices=(6, 8, 10, 12, 16, 20))
    args = parser.parse_args()
    workspace = args.workspace.resolve()
    workspace.mkdir(parents=True, exist_ok=False)
    root = Path(__file__).resolve().parents[1]
    revisions = {"0.4.1": "b1fb1437e2766dbf838741cbd1b30b03597198d8",
                 "candidate": read("git", "rev-parse", "HEAD", cwd=root)}
    probe = (root / "Benchmarks/WritePhases.swift").read_bytes()
    binaries = {key: build(root, workspace, key, sha, probe) for key, sha in revisions.items()}

    def run(key, i):
        return json.loads(read(binaries[key], workspace / f"data-{key}-{i}"))

    for key in revisions:
        run(key, "warmup")
    rows = []
    for i in range(args.rounds):
        order = list(revisions)
        if i % 2:
            order.reverse()
        for position, key in enumerate(order):
            rows.append({"round": i + 1, "position": position, "revision": key, "groups": run(key, i)})
    summary = {}
    for key in revisions:
        values = [r["groups"] for r in rows if r["revision"] == key]
        summary[key] = {name: {p: statistics.median(v[name][p] for v in values)
                               for p in ("p50", "p95", "p99", "mean")}
                        for name in values[0]}
    result = {
        "revisions": revisions, "rounds": args.rounds, "warmupRounds": 1,
        "platform": platform.platform(), "hardware": read("sysctl", "hw.model", "hw.ncpu", "hw.memsize"),
        "swift": read("swift", "--version"), "probeSHA256": hashlib.sha256(probe).hexdigest(),
        "instrumentationSHA256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "summary": summary, "raw": rows,
        "notes": [
            "1,000 sequential synchronized single-record writes per fresh directory, 256 bytes, no rotation.",
            "Four clock reads inside each instrumented write. No fault callback. Units are microseconds.",
            "OutsideSync subtracts the fsync interval from each individual total before aggregation.",
            "Nearest-rank percentiles per round followed by medians across rounds. Percentiles do not add.",
            "Use the uninstrumented comparison to report end-to-end changes."
        ],
    }
    args.output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
