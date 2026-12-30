#!/bin/bash
# scripts/ios-e2e.sh "iPhone 17" [auto|direct]: the iOS app in a simulator, driving the real host on this Mac.
set -uo pipefail
cd "$(dirname "$0")/.."
device="${1:-iPhone 17}"; transport="${2:-auto}"
work="$PWD/build/ios-e2e"; rm -rf "$work"; mkdir -p "$work/state" "$work/Shared"
for i in $(seq 200); do echo "Line $i the quick brown fox"; done > "$work/note.txt"
echo "An export from the Mac" > "$work/Shared/export.txt"
defaults write com.apple.TextEdit RichText -int 0
# A copy left open by an earlier run would, rightly, complain that its file has changed.
pkill -x TextEdit && sleep 2; rm -rf ~/Library/Containers/com.apple.TextEdit/Data/Library/Autosave\ Information ~/Library/Saved\ Application\ State/com.apple.TextEdit.savedState 2>/dev/null
defaults write com.apple.TextEdit NSQuitAlwaysKeepsWindows -bool false
defaults write app.denreach.host folders -data "$(printf '[{"id":"s","url":"file://%s/"}]' "$work/Shared" | xxd -p | tr -d '\n')"
open -a TextEdit "$work/note.txt"; sleep 4
xcrun simctl boot "$device" 2>/dev/null; xcrun simctl bootstatus "$device" >/dev/null
xcodebuild build-for-testing -project apps/DenReach.xcodeproj -scheme DenReach -destination "platform=iOS Simulator,name=$device" -derivedDataPath build/dd -quiet 2>&1 | grep -E "error:|FAILED"
# A simulator that has just booted keeps the whole Mac busy for minutes, and then nothing here is meaningful.
# This comes before the host starts, because its pairing code runs out.
for _ in $(seq 120); do sysctl -n vm.loadavg | awk '{exit !($2 < 15)}' && break; sleep 5; done; echo "load: $(sysctl -n vm.loadavg)"
DENREACH_STATE="$work/state" DENREACH_AUTOPAIR=1 DENREACH_LINK_FILE="$work/link" \
  "build/dd/Build/Products/Debug/DenReach.app/Contents/MacOS/DenReach" > "$work/host.log" 2>&1 &
host=$!
for _ in $(seq 40); do [ -s "$work/link" ] && break; sleep 0.5; done
# The test asks for the Mac to stop answering for a while, as one that is overloaded or out of reach does.
( while kill -0 $host 2>/dev/null; do if rm "$work/link.freeze" 2>/dev/null; then kill -STOP $host; sleep 20; kill -CONT $host; fi; sleep 0.5; done ) &
# Where the app spends its time, so a hang can be explained afterwards. SAMPLE=1 turns it on.
if [ "${SAMPLE:-0}" = 1 ]; then
  mkdir -p "$work/samples"
  ( while kill -0 $host 2>/dev/null; do
      p=$(pgrep -f 'CoreSimulator.*DenReach.app/DenReach' | head -1)
      if [ -n "$p" ]; then t=$(date +%H%M%S); echo "$t cpu $(ps -o %cpu=,time= -p "$p")" >> "$work/samples/cpu.txt"; sample "$p" 1 20 -file "$work/samples/$t.txt" >/dev/null 2>&1; fi
      sleep 6
    done ) &
fi
TEST_RUNNER_DENREACH_DROP="$work/link.drop" TEST_RUNNER_DENREACH_LINK="$(cat "$work/link")" TEST_RUNNER_DENREACH_TRANSPORT="$transport" \
  xcodebuild test-without-building -project apps/DenReach.xcodeproj -scheme DenReach -destination "platform=iOS Simulator,name=$device" \
  -derivedDataPath build/dd -resultBundlePath "$work/result.xcresult" 2>&1 | grep -E "error:|MEASURE|Test Case|TEST |failed" | sort -u
status=${PIPESTATUS[0]}
xcrun xcresulttool export attachments --path "$work/result.xcresult" --output-path "$work/shots" >/dev/null 2>&1
python3 - "$work/shots" <<'P'
import json, os, sys
d = sys.argv[1]
for t in json.load(open(d + "/manifest.json")):
    for a in t["attachments"]:
        n = a.get("suggestedHumanReadableName", a["exportedFileName"])
        old = f"{d}/{a['exportedFileName']}"
        if (n[0].isdigit() or n.startswith("missing")) and n.lower().endswith((".png", ".jpg", ".jpeg", ".heic")): os.rename(old, f"{d}/{n.split('_')[0]}{os.path.splitext(n)[1]}")
        else: os.remove(old)   # Xcode's own debugging attachments
P
kill -0 $host || { echo "The host crashed"; status=1; sleep 8; r="$(ls -t ~/Library/Logs/DiagnosticReports/DenReach*.ips 2>/dev/null | head -1)"; [ -n "$r" ] && python3 scripts/crash.py "$r"; }
# The app runs as an ordinary process here, so macOS writes its crash reports next to everything else.
[ $status = 0 ] || sleep 20
for r in $(find ~/Library/Logs/DiagnosticReports -name "DenReach*.ips" -newer "$work/link" 2>/dev/null); do echo "Crash report $(basename "$r")"; python3 scripts/crash.py "$r"; cp "$r" "$work/"; status=1; done
kill $host; tail -5 "$work/host.log"; rm -rf "$work/result.xcresult" "$work/state"
exit $status
