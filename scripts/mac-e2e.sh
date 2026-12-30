#!/bin/bash
# Runs the real host against a real TextEdit window and drives it with denreach-probe.
# Needs a Mac whose terminal has Screen Recording and Accessibility. CI runners do.
set -uo pipefail
cd "$(dirname "$0")/.."
work="$PWD/build/e2e"; rm -rf "$work"; mkdir -p "$work/state"
swift build --product denreach-probe > "$work/build.log" 2>&1 || { grep -A4 "error:" "$work/build.log" | head -40; exit 1; }
probe=".build/debug/denreach-probe"; export DENREACH_PROBE="$work/probe"
for i in $(seq 200); do echo "Line $i the quick brown fox"; done > "$work/note.txt"
defaults write com.apple.TextEdit RichText -int 0
defaults write com.apple.TextEdit NSQuitAlwaysKeepsWindows -bool false
defaults write app.denreach.host allowFit -bool true
defaults write app.denreach.host allowUnlock -bool true
fixture="$work/DialogFixture.app/Contents"; mkdir -p "$fixture/MacOS"
swiftc scripts/DialogFixture.swift -o "$fixture/MacOS/DialogFixture" || exit 1
printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.denreach.dialogfixture</string><key>CFBundleExecutable</key><string>DialogFixture</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > "$fixture/Info.plist"
open "$work/DialogFixture.app"; sleep 2; open -a TextEdit "$work/note.txt"; sleep 5
launch() {
  DENREACH_STATE="$work/state" DENREACH_AUTOPAIR=1 DENREACH_LINK_FILE="$work/link" \
    "build/dd/Build/Products/Debug/DenReach.app/Contents/MacOS/DenReach" >> "$work/host.log" 2>&1 &
  host=$!
}
launch
for _ in $(seq 40); do [ -s "$work/link" ] && break; sleep 0.5; done
if [ ! -s "$work/link" ]; then echo "The host did not start"; cat "$work/host.log"; exit 1; fi
status=0
$probe pair "$(cat "$work/link")" 127.0.0.1 || status=1
$probe catalog
$probe mac-e2e || status=1
pkill -x DialogFixture; sleep 1
$probe watch 3 "$work/key.h264"
$probe warm 20 || status=1
echo "== host killed while a window is narrowed"
before="$($probe bounds)"; $probe fit > "$work/fit.txt" 2>&1 & fit=$!
sleep 5; narrow="$(cat "$work/fit.txt")"; kill -9 $host; wait $fit 2>/dev/null; sleep 1; launch; sleep 4
after="$($probe bounds)"; echo "before $before, during $narrow, after relaunch $after"
if grep -q narrowed <<<"$narrow" && [ -n "$after" ] && [ "$before" = "$after" ]; then echo "PASS still paired, and the window is back"; else echo "FAIL relaunch"; status=1; fi
if [ "${CONSTRAIN:-0}" = 1 ]; then   # changes this Mac's packet filter, so CI only
  echo "== 5 Mbps, 80 ms round trip, 1% loss"
  sudo dnctl pipe 1 config bw 5Mbit/s delay 40 plr 0.01; sudo dnctl pipe 2 config bw 5Mbit/s delay 40 plr 0.01
  printf 'dummynet out quick on lo0 proto tcp from any to any port 47820 pipe 1\ndummynet out quick on lo0 proto tcp from any port 47820 to any pipe 2\npass all\n' | sudo pfctl -E -f - 2>/dev/null
  $probe warm 10 || status=1; $probe scrolling 8
  sudo pfctl -f /etc/pf.conf 2>/dev/null; sudo dnctl -q flush
fi
if [ "${LOCK:-0}" = 1 ]; then
  # Soon enough that macOS hasn't locked yet: by default it does a few seconds after the display sleeps.
  echo "== display asleep"
  for n in 1 2 3 4 5; do
  pmset displaysleepnow; sleep 1
  # Some Macs lock as the display sleeps. Then this can't be tested, and the lock checks below apply instead.
  asleep="$($probe warm 1)"; code=$?; echo "$asleep"
  if grep -q 'Mac is locked' <<<"$asleep"; then echo "UNTESTED opening with the display asleep: this Mac locked at once"; break; elif [ $code != 0 ]; then status=1; fi
  sleep 3; done; grep trace "$work/host.log" | tail -30
  if [ "${UNLOCK:-0}" = 1 ]; then echo "== Screen Sharing viewer, not locked"; $probe viewer "${MAC_USER:-$(whoami)}" "$work/desktop.ppm" && seen=1; fi
  echo "== locked"
  cat > "$work/lock.swift" <<'S'
import Foundation
let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW)
typealias F = @convention(c) () -> Int32
_ = unsafeBitCast(dlsym(h, "SACLockScreenImmediate"), to: F.self)()
S
  swiftc "$work/lock.swift" -o "$work/lock" 2>/dev/null && "$work/lock"; sleep 4
  $probe locked || status=1
  if [ "${UNLOCK:-0}" = 1 ]; then   # needs Screen Sharing on, and MAC_USER with MAC_PASSWORD allowed to use it
    echo "== unlock through macOS Screen Sharing"
    sleep 10   # macOS can still be ending the viewer's connection from a moment ago, and then it hangs up on this one
    MAC_PASSWORD="$MAC_PASSWORD" ${seen:+env} ${seen:+SEEN=1} $probe unlock "${MAC_USER:-$(whoami)}" "$work/lockscreen.ppm" || status=1
    for p in lockscreen desktop; do sips -s format png "$work/$p.ppm" --out "$work/$p.png" >/dev/null 2>&1; rm -f "$work/$p.ppm"; done
  fi
fi
# CPU time really spent over 20 quiet seconds. ps's %cpu is an average that still remembers the work before.
spent() { ps -o time= -p $host | awk -F: '{ t = 0; for (i = 1; i <= NF; i++) t = t * 60 + $i; print t }'; }
sleep 5; a=$(spent); sleep 20; b=$(spent)
echo "host idle: cpu $(echo "$a $b" | awk '{print ($2 - $1) / 20 * 100}')%, memory $(ps -o rss= -p $host | awk '{print $1/1024}') MB"
kill -0 $host 2>/dev/null || { echo "The host crashed"; status=1; sleep 8; r="$(ls -t ~/Library/Logs/DiagnosticReports/DenReach*.ips 2>/dev/null | head -1)"; [ -n "$r" ] && python3 scripts/crash.py "$r"; }
pkill -x DialogFixture; kill $host; tail -20 "$work/host.log"
exit $status
