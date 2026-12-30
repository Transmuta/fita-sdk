#!/usr/bin/env bash
# What the session recording weighs on a real Android phone: the same steps in the same app, with the recording and
# without it, taking turns, over adb. It prints the difference and compares it with the ceilings; it exits with 0 only when
# all of them hold.
#
#   e2e/android-weight.sh          # five turns of each, about 12 minutes; the phone unlocked, plugged in, and left alone
#   e2e/android-weight.sh 2        # two turns of each
#
# It needs a phone with USB debugging on (with more than one device, FITA_ANDROID_SERIAL says which), and what e2e/android.sh
# needs to build. The app is android/e2e, with R8, and is removed at the end; the Fita it talks to is this machine, through
# adb reverse, and nothing leaves it. An emulator is refused: its numbers say nothing (FITA_WEIGHT_TRY=1 runs it all the
# same, to try this script).
set -euo pipefail

rounds="${1:-5}"
root="$(cd "$(dirname "$0")/.." && pwd)"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
adb="$sdk/platform-tools/adb"
pkg=sh.fita.scenario
apk="$root/android/e2e/build/outputs/apk/release/e2e-release.apk"
# past these, the recording is not let out
max_cpu=5 max_mb=15 max_kbs=10 max_jank=1

if [ -z "${JAVA_HOME:-}" ] && command -v asdf >/dev/null; then
	JAVA_HOME="$(cd "$root/android" && asdf where java "$(awk '$1 == "java" {print $2}' .tool-versions)")"
	export JAVA_HOME
fi
export ANDROID_HOME="$sdk"

if [ -z "${FITA_ANDROID_SERIAL:-}" ]; then
	FITA_ANDROID_SERIAL="$("$adb" devices | awk '$2 == "device" {print $1}')"
	[ "$(printf '%s\n' "$FITA_ANDROID_SERIAL" | grep -c .)" = 1 ] || {
		echo "one phone has to be connected, with USB debugging allowed; with more, FITA_ANDROID_SERIAL says which:" >&2
		"$adb" devices >&2
		exit 64
	}
fi
a() { "$adb" -s "$FITA_ANDROID_SERIAL" "$@" </dev/null; }
sh_() { a shell "$@" | tr -d '\r'; }

if [ "$(sh_ getprop ro.kernel.qemu)" = 1 ] || [ "$(sh_ getprop ro.boot.qemu)" = 1 ]; then
	[ "${FITA_WEIGHT_TRY:-}" = 1 ] || { echo "this is an emulator: its numbers say nothing (FITA_WEIGHT_TRY=1 to try the script)" >&2; exit 64; }
	echo "an emulator, only to try the script: these numbers do not count"
fi
[ "$(sh_ getprop ro.build.version.sdk)" -ge 26 ] || { echo "the recording needs Android 8" >&2; exit 64; }
if sh_ pm path "$pkg" | grep -q '^package:'; then
	echo "$pkg is already on this phone: remove it first, it would be deleted at the end" >&2
	exit 64
fi

(cd "$root/android" && env -u FITA_KEY ./gradlew --console=plain -q :e2e:assembleRelease)

work="$(mktemp -d -t fita-weight-XXXXXX)"
awake="$(sh_ settings get global stay_on_while_plugged_in)"
server=""
finish() {
	[ -z "$server" ] || kill "$server" 2>/dev/null || true
	a uninstall "$pkg" >/dev/null 2>&1 || true
	[ -z "${port:-}" ] || a reverse --remove "tcp:$port" >/dev/null 2>&1 || true
	a shell settings put global stay_on_while_plugged_in "$awake" >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap finish EXIT

# a Fita that wants every visit recorded, and counts how much arrives
python3 -c '
import http.server, json, pathlib, sys
work = pathlib.Path(sys.argv[1])
class Fita(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def answer(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path.startswith("/v1/replay"):
            with (work / "bytes").open("a") as f: f.write(f"{len(body)}\n")
        app = self.path.startswith("/v1/app")
        out = json.dumps({"replay": {"enabled": True, "sample_rate": 1, "on_error": 1}} if app else {}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    do_GET = do_POST = answer
    def log_message(self, *args): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fita)
(work / "port").write_text(str(s.server_port))
s.serve_forever()' "$work" &
server=$!
for _ in $(seq 50); do [ -s "$work/port" ] && break; sleep 0.1; done
port="$(cat "$work/port")"
a reverse "tcp:$port" "tcp:$port" >/dev/null
a install "$apk" >/dev/null
a shell settings put global stay_on_while_plugged_in 7
a shell input keyevent KEYCODE_WAKEUP
a shell wm dismiss-keyguard

read -r wide tall < <(sh_ wm size | tail -1 | sed -nE 's/.*: ([0-9]+)x([0-9]+).*/\1 \2/p')
swipe() { a shell input swipe "$((wide / 2))" "$((tall * $1 / 100))" "$((wide / 2))" "$((tall * $2 / 100))" "$3"; }

# one minute of a person in a shop: goes down the list and up again, stops to read, touches
steps() {
	for _ in 1 2 3 4 5; do
		for _ in 1 2 3; do swipe 70 30 250; sleep 0.6; done
		sleep 3
		swipe 30 70 250
		sleep 0.6
		a shell input tap "$((wide / 2))" "$((tall / 2))"
		sleep 2
	done
}

ticks() { sh_ cat "/proc/$1/stat" | sed 's/.*) //' | awk '{print $12 + $13}'; }

# what one turn took: CPU in points of one core, memory in MB, network in KB/s, slow frames in points, the 95th frame in ms
turn() {
	local with="$1" pid before after from to mb frames
	a shell am force-stop "$pkg"
	a shell pm clear "$pkg" >/dev/null
	: >"$work/bytes"
	a shell am start -W -n "$pkg/.LaunchActivity" --es key fita_br_pub_test1234567890 --es host "http://127.0.0.1:$port" --es release 1 \
		--es open shop --ez replay "$with" >/dev/null
	sleep 6 # the start is not what is measured
	pid="$(sh_ pidof "$pkg")"
	a shell dumpsys gfxinfo "$pkg" reset >/dev/null
	before="$(ticks "$pid")"
	from="$(date +%s%N)"
	steps
	after="$(ticks "$pid")"
	to="$(date +%s%N)"
	frames="$(sh_ dumpsys gfxinfo "$pkg" | tr '\n' '~')"
	mb="$(sh_ dumpsys meminfo "$pkg" | sed -nE 's/.*TOTAL PSS: +([0-9]+).*/\1/p' | head -1)"
	[ "$(sh_ pidof "$pkg")" = "$pid" ] || { echo "the app closed in the middle of a turn" >&2; exit 1; }
	sleep 4 # the last chunk
	python3 - "$with" "$before" "$after" "$from" "$to" "$mb" "$work/bytes" "$(sh_ getconf CLK_TCK)" <<-PY | tee -a "$work/turns"
		import re, sys
		frames = """$frames"""
		on, before, after, start, end, kb, sent, hz = sys.argv[1:]
		seconds = (int(end) - int(start)) / 1e9
		got = [int(n) for n in open(sent).read().split()]
		slow = re.search(r"Janky frames: \d+ \(([\d.]+)%\)", frames)
		late = re.search(r"95th percentile: (\d+)ms", frames)
		n = re.search(r"Total frames rendered: (\d+)", frames)
		if on == "true" and not got: sys.exit("nothing of the recording arrived")
		if on == "false" and got: sys.exit("there was a recording in the turn without one")
		print("with   " if on == "true" else "without", f"cpu {(int(after) - int(before)) / int(hz) / seconds * 100:.2f} memory {int(kb) / 1024:.1f}",
		      f"network {sum(got) / 1024 / seconds:.2f} slow {float(slow[1]):.2f} late {late[1]} frames {n[1]}")
	PY
}

echo "$(sh_ getprop ro.product.manufacturer) $(sh_ getprop ro.product.model), Android $(sh_ getprop ro.build.version.release); cpu in points of one core, memory in MB, network in KB/s, slow frames in %, the 95th frame in ms"
turn true >/dev/null # the first one also pays for what the phone compiles and caches
: >"$work/turns"
for i in $(seq "$rounds"); do
	if [ $((i % 2)) = 1 ]; then turn false; turn true; else turn true; turn false; fi
done

python3 - "$work/turns" "$max_cpu" "$max_mb" "$max_kbs" "$max_jank" <<'PY'
import statistics, sys
turns = {"with": [], "without": []}
for line in open(sys.argv[1]):
    words = line.split()
    turns[words[0]].append({words[i]: float(words[i + 1]) for i in range(1, len(words), 2)})
bad = 0
for (name, unit), most in zip((("cpu", "points"), ("memory", "MB"), ("network", "KB/s"), ("slow", "points of slow frames")), map(float, sys.argv[2:])):
    on, off = (statistics.median(t[name] for t in turns[side]) for side in ("with", "without"))
    ok = on - off <= most
    bad += not ok
    print(f"  {'✓' if ok else '✕'} {name}: {on - off:+.2f} {unit} ({off:.2f} without, {on:.2f} with; at most {most:g})")
sys.exit(bad > 0)
PY
