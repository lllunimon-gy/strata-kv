#!/usr/bin/env python3
"""Build each README Swift example as an external package client, without running it."""
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = "Strata"
examples = re.findall(r"^```swift\n(.*?)^```\s*$", (ROOT / "README.md").read_text(encoding="utf-8"),
                      re.MULTILINE | re.DOTALL)
if not examples:
    raise SystemExit("No Swift examples found in README.md")

with tempfile.TemporaryDirectory(prefix="ReadmeClient-") as directory:
    workspace = Path(directory)
    targets = []
    for index, source in enumerate(examples, start=1):
        name = f"Example{index}"
        target = workspace / "Sources" / name
        target.mkdir(parents=True)
        (target / "main.swift").write_text(source, encoding="utf-8")
        targets.append(f'.executableTarget(name: "{name}", dependencies: ['
                       f'.product(name: "{PRODUCT}", package: "LocalLibrary")])')
    manifest = f"""// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "ReadmeClient", platforms: [.macOS(.v12)],
    dependencies: [.package(name: "LocalLibrary", path: {json.dumps(str(ROOT), ensure_ascii=False)})],
    targets: [{", ".join(targets)}]
)
"""
    (workspace / "Package.swift").write_text(manifest, encoding="utf-8")
    subprocess.run(["swift", "build", "--package-path", workspace], check=True)
    print(f"Compiled {len(examples)} README example(s) against {PRODUCT}")
