#!/bin/bash
set -euo pipefail
cd "$SRCROOT/build/tvbox-silicon"
runtime="$PWD/build/AppleRuntime/$PLATFORM_NAME"
app="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
Scripts/check-java-host.sh "$runtime/Resources/JavaHost/host.jar"
Scripts/check-apple-runtime.sh "$runtime"
for folder in lib JavaHost; do
  rsync -a --delete "$runtime/Resources/$folder/" "$app/$folder/"
done
# Upstream signs nested frameworks only when the app itself is being signed.
SRCROOT="$PWD" bash Scripts/embed-apple-python.sh
SRCROOT="$PWD" bash Scripts/embed-node-mobile.sh
if [ "$CONFIGURATION" = Release ]; then
  bash "$SRCROOT/Tests/Playback/ScriptHosts.sh" "$app"
fi
cp LICENSE "$app/TVBox-LICENSE.txt"
{
  cat App/Resources/ThirdPartyNotices.txt
  printf '\n\niOS Python runtime (BeeWare Python-Apple-support)\n'
  printf 'CPython is distributed under the PSF License. Package licenses are in PythonHost/site-packages/*.dist-info/.\n'
  if [ -s "$app/python/lib/python3.14/LICENSE.txt" ]; then
    cat "$app/python/lib/python3.14/LICENSE.txt"
  fi
  if ! grep -Fq '# mpv and libplacebo' App/Resources/ThirdPartyNotices.txt; then
    printf '\n\n'
    cat Vendor/MPV/UPSTREAM.md Vendor/MPV/LICENSE
  fi
} > "$app/ThirdPartyNotices.txt"
cp "$SRCROOT/scripts/tvbox-revision" "$app/TVBox-revision.txt"
