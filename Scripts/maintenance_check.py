"""Check that the offline CLI does not create a lease, recover tails or modify evidence."""
import json
from pathlib import Path
import subprocess
import tempfile


TOOL = Path(__file__).resolve().parents[1] / ".build/debug/strata-tool"


def inspect(root, expected):
    def image():
        return {p.name: p.read_bytes() for p in root.iterdir()}

    before = image()
    result = subprocess.run([TOOL, "maintenance", root], text=True, capture_output=True)
    if result.returncode != expected or image() != before:
        raise RuntimeError(f"Unexpected maintenance side effects or status {result.returncode}: {result.stderr}")
    if expected:
        if result.stdout.strip() or not result.stderr.strip():
            raise RuntimeError("Invalid input must produce an error, not a recommendation")
        return None
    return json.loads(result.stdout)


with tempfile.TemporaryDirectory(prefix="StrataCLI-") as directory:
    root = Path(directory) / "store"
    subprocess.run([TOOL, "seed", root], check=True)
    (root / ".strata.lock").unlink()
    log = root / "store.log"
    valid = log.read_bytes()
    plan = inspect(root, 0)
    if (plan["visibleKeys"], plan["visibleValueBytes"], plan["logBytes"], plan["reasons"]) != (2, 6, len(valid), []):
        raise RuntimeError("Unexpected read-only maintenance report")
    log.write_bytes(valid[:-1])
    inspect(root, 1)
    log.write_bytes(bytes([valid[0] ^ 1]) + valid[1:])
    inspect(root, 1)
    print("Verified maintenance on intact, truncated and corrupt logs without modifying the directory")
