#!/bin/bash
# scripts/package.sh: everything a Mac can build, into dist/. Mac app in a DMG, unsigned iPhone and iPad app, simulator app.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' apps/project.yml)"
products=build/dd/Build/Products; rm -rf dist build/dmg; mkdir -p dist build/dmg
scripts/generate-project.sh
scripts/build.sh host; scripts/build.sh ios; scripts/build.sh sim
codesign --verify --deep --strict "$products/Release/DenReach.app"
cp -R "$products/Release/DenReach.app" build/dmg/; ln -s /Applications build/dmg/Applications; cp docs/THIRD-PARTY.txt build/dmg/
hdiutil create -volname DenReach -srcfolder build/dmg -format UDZO -ov "dist/DenReach-$version-mac.dmg" >/dev/null
mkdir -p build/ipa/Payload; rm -rf build/ipa/Payload/*; cp -R "$products/Release-iphoneos/DenReach.app" build/ipa/Payload/
(cd build/ipa && zip -qry "../../dist/DenReach-$version-ios-unsigned.ipa" Payload)
ditto -c -k --keepParent "$products/Release-iphonesimulator/DenReach.app" "dist/DenReach-$version-ios-simulator.zip"
ls -l dist
