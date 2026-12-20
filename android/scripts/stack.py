#!/usr/bin/env python3
"""The functions in the stack of a fita-android-ndk record, from newest to oldest.

Reads the record from standard input and looks up each address in the .so files with symbols, by build id,
with the NDK's llvm-symbolizer. It serves the test on the device (e2e/android.sh native), without a Fita up.

    scripts/stack.py <llvm-symbolizer> <folder with the .so files> < record.txt
"""
import pathlib
import re
import subprocess
import sys

tool, folder = sys.argv[1:3]
libs = {}
for so in pathlib.Path(folder).rglob("*.so"):
    raw = so.read_bytes()
    # the build id note: the size of the name (4), that of the id, the type (3) and "GNU"
    m = re.search(rb"\x04\0\0\0(.)\0\0\0\x03\0\0\0GNU\0", raw, re.S)
    if m:
        libs[raw[m.end():m.end() + m.group(1)[0]].hex()] = so

frames, images = [], []
for line in sys.stdin.read().split("\n"):
    if line.startswith("frame "):
        frames.append(int(line[6:], 16))
    elif line.startswith("image "):
        base, size, build_id, name, _path = line[6:].split(" ", 4)
        images.append((int(base, 16), int(size, 16), build_id, name))
for i, address in enumerate(frames):
    found = next(((b, bid, n) for b, s, bid, n in images if b <= address < b + s), None)
    if not found:
        print("?")
    elif found[1] not in libs:
        print(f"[{found[2]}]")
    else:
        # the top line is exact; the others are the return of the call
        at = hex(address - found[0] - (1 if i else 0))
        out = subprocess.run([tool, "--functions", "--no-inlines", f"--obj={libs[found[1]]}", at], capture_output=True, text=True, check=True)
        print(out.stdout.split("\n")[0])
