#!/bin/bash
# Exercise the settings from the patched TVCore and the app's drop counters without an Apple SDK or network.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
core="${1:-$here/../../build/tvbox-silicon/Sources/TVCore}"
out="${2:-$here/../../build/mpv-opening-check}"
mkdir -p "$out"
{
  echo 'import Foundation'
  sed -n '/^public struct MPVOpening: Sendable {$/,/^}$/p' "$core/MPVPlayer.swift"
  sed -n '/^struct MPVDropCounter {$/,/^}$/p' "$here/../../Sources/App/CompatibilityPlayer.swift"
} > "$out/MPVOpeningPolicy.swift"
swiftc -swift-version 6 "$out/MPVOpeningPolicy.swift" "$here/MPVOpeningCheck.swift" -o "$out/check-mpv-opening"
"$out/check-mpv-opening"
