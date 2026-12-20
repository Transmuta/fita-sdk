#!/usr/bin/env python3
"""The newest stable version of a pub.dev package that is already past the 7-day quarantine.

    scripts/newest.py logging      # 1.3.0
"""
import datetime
import json
import re
import sys
import urllib.request

name = sys.argv[1]
with urllib.request.urlopen(f"https://pub.dev/api/packages/{name}", timeout=30) as r:
    versions = json.load(r)["versions"]
limit = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=7)
good = [
    v for v in versions
    if re.fullmatch(r"\d+\.\d+\.\d+", v["version"])
    and not v.get("retracted")
    and datetime.datetime.fromisoformat(v["published"].replace("Z", "+00:00")) <= limit
]
print(max(good, key=lambda v: tuple(int(x) for x in v["version"].split(".")))["version"])
