#!/bin/bash
# Runs the real host against a real TextEdit window and drives it with denreach-probe.
# Needs a Mac whose terminal has Screen Recording and Accessibility. CI runners do.
set -uo pipefail
cd "$(dirname "$0")/.."
work="$PWD/build/e2e"; rm -rf "$work"; mkdir -p "$work/state"
swift build --product denreach-probe 2>&1 | tail -1
probe=".build/debug/denreach-probe"; export DENREACH_PROBE="$work/probe"
for i in $(seq 200); do echo "Line $i the quick brown fox"; done > "$work/note.txt"
defaults write com.apple.TextEdit RichText -int 0
defaults write com.apple.TextEdit NSQuitAlwaysKeepsWindows -bool false
defaults write app.denreach.host allowFit -bool true
defaults write app.denreach.host allowUnlock -bool true
open -a TextEdit "$work/note.txt"; sleep 5
DENREACH_STATE="$work/state" DENREACH_AUTOPAIR=1 DENREACH_LINK_FILE="$work/link" \
  "build/dd/Build/Products/Debug/DenReach.app/Contents/MacOS/DenReach" > "$work/host.log" 2>&1 &
host=$!
for _ in $(seq 40); do [ -s "$work/link" ] && break; sleep 0.5; done
if [ ! -s "$work/link" ]; then echo "The host did not start"; cat "$work/host.log"; exit 1; fi
status=0
$probe pair "$(cat "$work/link")" 127.0.0.1 || status=1
$probe catalog
$probe mac-e2e || status=1
$probe watch 3 "$work/key.h264"
$probe warm 20
if [ "${LOCK:-0}" = 1 ]; then
  # Soon enough that macOS hasn't locked yet: by default it does a few seconds after the display sleeps.
  echo "== display asleep"; pmset displaysleepnow; sleep 2; $probe warm 1 || status=1
  echo "== locked"
  cat > "$work/lock.swift" <<'S'
import Foundation
let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW)
typealias F = @convention(c) () -> Int32
_ = unsafeBitCast(dlsym(h, "SACLockScreenImmediate"), to: F.self)()
S
  swiftc "$work/lock.swift" -o "$work/lock" 2>/dev/null && "$work/lock"; sleep 4
  $probe locked || status=1
  if [ "${UNLOCK:-0}" = 1 ]; then   # CI only: changes the throwaway machine's password and turns on Screen Sharing
    echo "== unlock through macOS Screen Sharing"
    MAC_PASSWORD="$MAC_PASSWORD" $probe unlock "$(whoami)" "$work/lockscreen.ppm" || status=1
    sips -s format png "$work/lockscreen.ppm" --out "$work/lockscreen.png" >/dev/null 2>&1; rm -f "$work/lockscreen.ppm"
  fi
fi
ps -o %cpu=,rss= -p $host | awk '{print "host idle: cpu " $1 "%, memory " $2/1024 " MB"}'
kill -0 $host 2>/dev/null || { echo "The host crashed"; status=1; }
kill $host; tail -20 "$work/host.log"
exit $status
