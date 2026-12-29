#!/bin/bash
# Keep Python and Node independent of Java, FFmpeg and mpv cache keys.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
revision=$(cat scripts/tvbox-revision)
cd build/tvbox-silicon
test "$(git rev-parse HEAD)" = "$revision"

# The pinned upstream fetcher validates the archive and license, then relinks the cache.
bash Scripts/fetch-node-mobile.sh
node=build/NodeMobile/NodeMobile.xcframework
test -s build/NodeMobile/LICENSE.node
xcrun lipo "$node/ios-arm64/NodeMobile.framework/NodeMobile" -verify_arch arm64
simulator=ios-arm64-simulator
if [ ! -d "$node/$simulator/NodeMobile.framework" ]; then simulator=ios-arm64_x86_64-simulator; fi
xcrun lipo "$node/$simulator/NodeMobile.framework/NodeMobile" -verify_arch arm64

for target in ios ios-simulator; do
  sdk=iphoneos
  if [ "$target" = ios-simulator ]; then sdk=iphonesimulator; fi
  out="build/ApplePython/$sdk"
  if [ "$(cat "$out/.tvbox-revision" 2>/dev/null || true)" = "$revision" ] &&
     bash "$root/Tests/Playback/ScriptHosts.sh" "$out" python; then
    echo "Reusing Python for $sdk"
    continue
  fi
  if [ -z "${HOST_PYTHON:-}" ] && ! command -v python3.14 >/dev/null && command -v brew >/dev/null; then
    export HOST_PYTHON="$(brew --prefix python@3.14)/bin/python3.14"
  fi
  bash Scripts/build-apple-python.sh "$target"
  # Some support archives omit the license from the trimmed standard library.
  if [ ! -s "$out/python/lib/python3.14/LICENSE.txt" ]; then
    stdlib=$("${HOST_PYTHON:-python3.14}" -I -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')
    cp "$stdlib/LICENSE.txt" "$out/python/lib/python3.14/LICENSE.txt"
  fi
  bash "$root/Tests/Playback/ScriptHosts.sh" "$out" python
  echo "$revision" > "$out/.tvbox-revision"
done
