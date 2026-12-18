#!/bin/bash
# Prints the UDID of a simulator to run on: $SIM by name when set, else the
# available iPhone on the newest iOS runtime. Runs on a Mac.
set -euo pipefail
SIM="${SIM:-}" python3 -c '
import json, os, re, subprocess, sys
want = os.environ.get("SIM", "")
devices = json.loads(subprocess.run(["xcrun", "simctl", "list", "devices", "available", "-j"],
                                    capture_output=True, text=True, check=True).stdout)["devices"]
def version(runtime):
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    return (int(m.group(1)), int(m.group(2))) if m else (0, 0)
best = None
for runtime, group in sorted(devices.items(), key=lambda kv: version(kv[0]), reverse=True):
    if "iOS" not in runtime:
        continue
    for d in group:
        if want and d["name"] == want:
            print(d["udid"]); sys.exit(0)
        if not want and best is None and d["name"].startswith("iPhone"):
            best = d["udid"]
if best:
    print(best)
'
