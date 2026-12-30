#!/bin/bash
# scripts/build.sh host|ios|sim [Debug|Release]
# host: Mac app. ios: unsigned device build. sim: iPhone simulator build. Products land in build/dd/Build/Products.
set -euo pipefail
cd "$(dirname "$0")/.."
config="${2:-Release}"
[ -d apps/DenReach.xcodeproj ] || scripts/generate-project.sh
case "${1:-}" in
  host) args=(-scheme DenReachHost -destination "generic/platform=macOS") ;;
  ios) args=(-scheme DenReach -destination "generic/platform=iOS" CODE_SIGNING_ALLOWED=NO) ;;
  sim) args=(-scheme DenReach -destination "generic/platform=iOS Simulator" ARCHS=arm64) ;;
  *) echo "usage: scripts/build.sh host|ios|sim [Debug|Release]" >&2; exit 2 ;;
esac
mkdir -p build
if ! xcodebuild build -project apps/DenReach.xcodeproj -configuration "$config" -derivedDataPath build/dd "${args[@]}" > build/xcodebuild.log 2>&1; then
  grep -E "error:|failed|FAILED" build/xcodebuild.log | sort -u | head -60; tail -5 build/xcodebuild.log; exit 1
fi
grep -E "warning: " build/xcodebuild.log | grep -E "/apps/" | sort -u | head -30 || true
echo "Built $1 ($config)"
