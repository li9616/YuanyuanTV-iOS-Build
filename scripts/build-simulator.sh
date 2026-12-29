#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/prepare-app.sh
bash Tests/Playback/MediaOpening.sh
bash Tests/Playback/MPVOpening.sh
swiftc -swift-version 6 build/tvbox-silicon/Sources/TVCore/GitHubMirrors.swift \
  scripts/ScriptMirrors.swift Tests/Playback/ScriptMirrorCheck.swift -o build/check-mirrors
build/check-mirrors
xcodebuild -project YuanyuanTV.xcodeproj -scheme YuanyuanTV \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$PWD/build/Simulator" CODE_SIGNING_ALLOWED=NO build
