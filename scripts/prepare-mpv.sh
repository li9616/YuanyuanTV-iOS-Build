#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
key=$(shasum -a 256 scripts/tvbox-revision scripts/prepare-tvbox.sh scripts/prepare-mpv.sh scripts/mpv-frame.patch)
root=$PWD
cd build/tvbox-silicon
dest=build/MPV/MPV.xcframework

check_mpv() {
  test -s "$dest/Info.plist" || return 1
  local arch
  for arch in ios-arm64 ios-arm64-simulator; do
    test -s "$dest/$arch/Headers/mpv/client.h" || return 1
    test -s "$dest/$arch/Headers/mpv/stream_cb.h" || return 1
    xcrun lipo "$dest/$arch/libMPV.a" -verify_arch arm64 || return 1
  done
}
if [ "$(cat build/MPV/.runtime-key 2>/dev/null || true)" = "$key" ] && check_mpv; then
  echo "Reusing mpv for iPhone and Simulator"
  exit 0
fi

# prepare-tvbox.sh materializes both XCFrameworks. The upstream recipe expects symlinks
# and would otherwise rebuild those libraries for all six platforms.
for arch in ios-arm64 ios-arm64-simulator; do
  test -s "build/FFmpeg/FFmpeg.xcframework/$arch/libFFmpeg.a"
  test -s "build/LibASS/LibASS.xcframework/$arch/libASS.a"
done
sed -e '/^Scripts\/build-apple-ffmpeg\.sh /d' -e '/^Scripts\/build-apple-libass\.sh /d' \
  -e 's|^FFMPEG=.*|FFMPEG="$PWD/build/FFmpeg/FFmpeg.xcframework"|' \
  -e 's|^LIBASS=.*|LIBASS="$PWD/build/LibASS/LibASS.xcframework"|' \
  Scripts/build-apple-mpv.sh > Scripts/ios-mpv.sh
cp "$root/scripts/mpv-frame.patch" Vendor/MPV/patches/0007-yuanyuan-frames.patch
work=$(mktemp -d "$PWD/build/mpv.XXXXXX")
trap 'rm -rf "$work"' EXIT
MPV_SLICES="ios ios-simulator" TVBOX_MPV_CACHE="$work" bash Scripts/ios-mpv.sh
# A runner's absolute cache symlink would be broken on the next build.
product=$(readlink "$dest")
unlink "$dest"
mv "$product" "$dest"
check_mpv
echo "$key" > build/MPV/.runtime-key
