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
cp LICENSE "$app/TVBox-LICENSE.txt"
{
  cat App/Resources/ThirdPartyNotices.txt
  if ! grep -Fq '# mpv and libplacebo' App/Resources/ThirdPartyNotices.txt; then
    printf '\n\n'
    cat Vendor/MPV/UPSTREAM.md Vendor/MPV/LICENSE
  fi
} > "$app/ThirdPartyNotices.txt"
cp "$SRCROOT/scripts/tvbox-revision" "$app/TVBox-revision.txt"
