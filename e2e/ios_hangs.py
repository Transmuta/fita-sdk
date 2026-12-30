#!/usr/bin/env python3
"""The app hangs that reached the stand-in for Fita (e2e/fake_fita.py), with what the main thread was doing: the names come
from the process, which has to be still open.

    e2e/ios_hangs.py <the folder of e2e/fake_fita.py> <pid>
"""

import json
import pathlib
import subprocess
import sys

folder, pid = pathlib.Path(sys.argv[1]), sys.argv[2]
for line in (folder / "sent.jsonl").read_text("utf-8").splitlines():
    body = json.loads(line)["body"]
    if '"AppHang"' not in body:
        continue
    for item in body.splitlines():
        try:
            event = json.loads(item)
        except ValueError:
            continue
        values = (event.get("exception") or {}).get("values") if isinstance(event, dict) else None
        if not values or values[-1].get("type") != "AppHang":
            continue
        print(f"  a hang: {json.dumps(event.get('extra'))} in {json.dumps((event.get('tags') or {}))}")
        # the innermost first
        frames = (values[-1].get("stacktrace") or {}).get("frames", [])[::-1][:60]
        names = subprocess.run(["atos", "-p", pid, *[f["instruction_addr"] for f in frames]], capture_output=True, text=True)
        said = names.stdout.splitlines()
        for i, frame in enumerate(frames):
            print(f"    {said[i] if i < len(said) else frame['instruction_addr']}  [{frame.get('package', '?')}]"[:200])
