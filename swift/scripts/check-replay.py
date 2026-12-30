#!/usr/bin/env python3
"""What arrived of `e2e/ios-simulator.sh replay`, against how the screens really looked. Every screen was opened with two
secrets, and the two pictures have to be the same; while something moved, no picture may have strokes as thin as a letter's.

    swift/scripts/check-replay.py <the folder of e2e/fake_fita.py> <swift/e2e/simulator/replay>

The pictures are opened with `sips`, which macOS has, or with ffmpeg. The ones that arrived stay beside the real ones, as
`<screen>-sent.jpg`.
"""

import base64
import json
import pathlib
import shutil
import struct
import subprocess
import sys

SECRETS = ("47119034", "82605517")
sent, real = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
facts = json.loads((real / "facts.json").read_text("utf-8"))
problems = 0


def expect(what, ok):
    global problems
    print(("  ok  " if ok else "  NO  ") + what)
    problems += not ok


class Picture:
    """The pixels of a file, in rows of (r, g, b)."""

    def __init__(self, file):
        bmp = file.with_suffix(".bmp")
        if shutil.which("sips"):
            command = ["sips", "-s", "format", "bmp", str(file), "--out", str(bmp)]
        else:
            command = ["ffmpeg", "-loglevel", "error", "-y", "-i", str(file), str(bmp)]
        subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
        data = bmp.read_bytes()
        bmp.unlink()
        start, self.w, height, bits = *struct.unpack_from("<I", data, 10), *struct.unpack_from("<ii", data, 18), *struct.unpack_from("<H", data, 28)
        assert bits in (24, 32), f"{file}: {bits} bits"
        self.h, size = abs(height), bits // 8
        line = (self.w * size + 3) // 4 * 4
        self.rows = []
        for y in range(self.h):
            at = start + (y if height < 0 else self.h - 1 - y) * line
            row = data[at:at + self.w * size]
            self.rows.append(list(zip(row[2::size], row[1::size], row[0::size])))


def different(a, b):
    """How many places are of another colour, each as thick as the stroke of a letter."""
    if (a.w, a.h) != (b.w, b.h):
        return -1
    other = [[abs(p[0] - q[0]) + abs(p[1] - q[1]) + abs(p[2] - q[2]) > 120 for p, q in zip(*rows)] for rows in zip(a.rows, b.rows)]
    return sum(up[x] and up[x + 1] and down[x] and down[x + 1] for up, down in zip(other, other[1:]) for x in range(a.w - 1))


def strokes(picture, start=0.0, end=1.0):
    """Along the rows, how many times the light changes and is back within a few points: the strokes of letters."""
    n = 0
    for row in picture.rows[int(picture.h * start):int(picture.h * end):2]:
        light = [(r * 3 + g * 6 + b) // 10 for r, g, b in row]
        x = 1
        while x < picture.w - 7:
            before = light[x - 1]
            if abs(light[x + 1] - before) >= 40:
                back = next((w for w in range(2, 8) if abs(light[x + w] - before) < 15), 0)
                n += back > 0
                x += back
            x += 1
    return n


def image(event):
    data = event["data"]
    if event["type"] == 3:
        return data["attributes"][0]["attributes"]["src"]
    if event["type"] == 2:
        return data["node"]["childNodes"][1]["childNodes"][1]["childNodes"][0]["attributes"]["src"]
    return None


def texts(value):
    """Every text and number of what was sent, but the pictures and the clocks, which have any four digits by chance."""
    if isinstance(value, dict):
        for name, inner in value.items():
            if name not in ("timestamp", "started_at"):
                yield from texts(inner)
    elif isinstance(value, list):
        for inner in value:
            yield from texts(inner)
    elif not str(value).startswith("data:image/"):
        yield str(value)


requests = [json.loads(line) for line in (sent / "sent.jsonl").read_text("utf-8").splitlines()]
chunks = [json.loads(r["body"]) for r in requests if r["path"].startswith("/v1/replay")]
pictures, touches, moments, largest = {}, {}, {}, 0
for chunk in chunks:
    name = chunk["path"].lstrip("/")
    since, until = facts.get(name, (0, float("inf")))
    for event in chunk["events"]:
        source = image(event)
        if source:
            assert source.startswith("data:image/jpeg;base64,"), source[:40]
            raw = base64.b64decode(source.split(",", 1)[1])
            largest = max(largest, len(raw))
            if since <= event["timestamp"] <= until:
                pictures.setdefault(name, []).append(raw)
                moments.setdefault(name, []).append(f"{(event['timestamp'] - since) / 1000:.1f}")
        elif event["type"] == 5 and event["data"]["payload"]["kind"] in ("click", "rage"):
            touches.setdefault(name, []).append(event["data"]["payload"])


print("  pictures: " + ", ".join(f"{name} {len(found)}" for name, found in pictures.items()))
for name in ("kinds-a", "scrolling", "animating", "shown-moving", "changing"):
    print(f"  {name}: pictures {', '.join(moments.get(name, []))} s after it began")


def opened(name, raw, n=""):
    file = real / f"{name}{n}-sent.jpg"
    file.write_bytes(raw)
    return Picture(file)


expect(f"{len(chunks)} chunks, compressed on the way", chunks and all(
    r["headers"].get("Content-Encoding") == "gzip" for r in requests if r["path"].startswith("/v1/replay")))
expect(f"the largest picture has {largest} bytes", 0 < largest < 60_000)

last = {}
for name in ("shop", "dialog", "keyboard", "kinds", "swiftui", "keypad", "shown"):
    if not all(pictures.get(name + side) for side in ("-a", "-b")):
        expect(f"{name}: there are pictures", False)
        continue
    one, two = (opened(name + side, pictures[name + side][-1]) for side in ("-a", "-b"))
    last[name] = one
    other = different(one, two)
    expect(f"{name}: the same picture with the two secrets ({other} points differ)", other == 0)
    if name == "dialog" and "shop" in last:
        over = different(one, last["shop"])
        expect(f"dialog: it is there, over the shop ({over} points)", over > 9_000)
    # with the pixels of what the app shows
    if name != "shown":
        was, now = strokes(Picture(real / f"{name}-a.jpg")), strokes(one)
        expect(f"{name}: {now} strokes as thin as a letter's; the real screen has {was}", was > 0 and now * 50 <= max(was, 500))

for name in ("scrolling", "animating", "shown-moving", "changing"):
    found = pictures.get(name, [])
    worst = max((strokes(opened(name, raw, f"-{i}")) for i, raw in enumerate(found)), default=0)
    expect(f"{name}: {len(found)} pictures, none with strokes (the worst has {worst})", len(found) >= 2 and worst <= 60)

written = strokes(last["shown"], 0.05, 0.25) if "shown" in last else 0
expect(f"shown: what the app chose to show can be read ({written} strokes)", written > 200)
expect("a screen that is never recorded left nothing", not any(name.startswith("pin") for name in [*pictures, *touches]))
expect("a touch on the keypad is not told", not any(name.startswith("keypad") for name in touches))
expect("a touch on an option is not told", not any(name.startswith("kinds") for name in touches))
left, top, right, bottom = facts["pay"]
# one in each side. On a machine this slow the SDK may let one go (`Pace.isLight`), but never tells another place
paid = [touches.get("shop" + side, []) for side in ("-a", "-b")]
expect(f"the touch on the button is: {paid}", any(paid) and all(len(told) <= 1 for told in paid) and all(
    left < told["x"] < right and top < told["y"] < bottom for told in sum(paid, [])))
told = [t for chunk in chunks for t in texts(chunk) if any(s[4:] in t for s in SECRETS)]
expect(f"no secret is in any text of what left {told}", not told)
sys.exit(1 if problems else 0)
