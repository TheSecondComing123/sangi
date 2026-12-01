#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export TMPDIR=${TMPDIR:-/private/tmp}
swift build -c release --disable-sandbox
python3 - .build/release/Sangi <<'PY'
import json
import subprocess
import sys

binary = sys.argv[1]
failures = []
for bench in ("summon", "typing", "saturated-typing", "metadata", "caps"):
    result = subprocess.run([binary, "--bench", bench], capture_output=True, text=True, timeout=90)
    if result.returncode:
        sys.exit("\n".join(result.stderr.splitlines()[-12:]))
    rows = json.loads(result.stdout)
    print(bench, json.dumps(rows), flush=True)
    for row in rows:
        if bench == "summon":
            passed = row["count"] >= 20 and row["median"] < {"warm": 50, "cold": 150}[row["name"]]
        elif bench in ("typing", "saturated-typing"):
            passed = row["count"] >= 50 and row["p95"] < 150
        elif bench == "metadata":
            passed = row["count"] >= 101 and row["p95"] <= 1 and row["nativeJobs"] == 0
        else:
            passed = row["flintMilliseconds"] <= 2000
        if not passed:
            failures.append(f'{bench}/{row["name"]}')
if failures:
    sys.exit("Failed performance gates: " + ", ".join(failures))
PY
