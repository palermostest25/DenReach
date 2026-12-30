#!/bin/sh
# Creates apps/DenReach.xcodeproj from apps/project.yml. Needs: brew install xcodegen
cd "$(dirname "$0")/../apps" && xcodegen generate --quiet
