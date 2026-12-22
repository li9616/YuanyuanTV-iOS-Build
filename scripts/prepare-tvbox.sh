#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
revision=$(cat scripts/tvbox-revision)
src="$root/build/tvbox-silicon"
if [ ! -d "$src/.git" ]; then
  git init -q "$src"
  git -C "$src" remote add origin https://github.com/jo32/tvbox-silicon.git
fi
if [ "$(git -C "$src" rev-parse --verify HEAD 2>/dev/null || true)" != "$revision" ]; then
  git -C "$src" fetch --depth 1 origin "$revision"
  git -C "$src" checkout --detach "$revision"
fi
test "$(git -C "$src" rev-parse HEAD)" = "$revision"
cd "$src"
case "${1:-all}" in
  sources) exit 0 ;;
  media|runtime|all) ;;
  *) exit 2 ;;
esac

if [ "${1:-all}" != media ]; then
  # The simulator and the phone need separate arm64 archives.
  for target in ios ios-simulator; do
    sdk=iphoneos
    if [ "$target" = ios-simulator ]; then sdk=iphonesimulator; fi
    out="build/AppleRuntime/$sdk"
    if [ ! -s "$out/lib/libTVAppleRuntime.a" ] || [ ! -s "$out/Resources/lib/lib/modules" ]; then
      if [ ! -s build/JavaHost/host.jar ]; then Scripts/build-java-host.sh; fi
      Scripts/package-apple-runtime.sh "$target"
    fi
    bash "$root/scripts/update-java-host.sh" "$src" "$src/$out/Resources/JavaHost"
    Scripts/check-java-host.sh "$out/Resources/JavaHost/host.jar"
    Scripts/check-apple-runtime.sh "$out"
    xcrun lipo "$out/lib/libTVAppleRuntime.a" -verify_arch arm64
  done
fi
if [ "${1:-all}" != runtime ]; then
  for name in ffmpeg libass; do
    product=FFmpeg
    if [ "$name" = libass ]; then product=LibASS; fi
    dest="build/$product/$product.xcframework"
    if [ ! -f "$dest/Info.plist" ]; then
      # Keep both iOS slices. The upstream scripts also build four Mac and Apple TV slices.
      sed -e '/^build_slice macos-/d' -e '/^build_slice tvos/d' \
        -e '/^mkdir -p "\$WORK\/install-macos/d' -e '/^lipo -create/d' \
        -e '/^rm -rf "\$WORK\/install-macos/d' \
        -e 's/for slice in macos ios ios-simulator tvos tvos-simulator/for slice in ios ios-simulator/' \
        "Scripts/build-apple-$name.sh" > "Scripts/ios-$name.sh"
      bash "Scripts/ios-$name.sh"
      # Keep the result self-contained when moved through the CI cache.
      if [ -L "$dest" ]; then
        cp -RL "$dest" "$dest.copy"
        unlink "$dest"
        mv "$dest.copy" "$dest"
      fi
    fi
    test -f "$dest/Info.plist"
  done
fi
