#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
app="$PWD/build/Simulator/Build/Products/Debug-iphonesimulator/YuanyuanTV.app"
test -s "$app/JavaHost/host.jar"
phone=$(xcrun simctl list devices available -j | python3 -c '
import sys, json
devices = json.load(sys.stdin)["devices"]
print(next(d["udid"] for r,items in reversed(list(devices.items())) if ".iOS-" in r for d in items if d["name"].startswith("iPhone")))
')
xcrun simctl bootstatus "$phone" -b
xcrun simctl install "$phone" "$app"
bundle=com.yuanyuan.tv.ios
sandbox=$(xcrun simctl get_app_container "$phone" "$bundle" data)
report="$sandbox/Documents/playback-test.txt"
mkdir -p "$sandbox/Documents"
: > "$report"
if [[ ${1:-} == -offlineAudio ]]; then
  export YY_TEST_CLIP="$sandbox/Documents/Tide-video.mp4"
fi
python3 Tests/Playback/server.py &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
curl -fsS --retry 5 --retry-connrefused http://127.0.0.1:18746/source.json > /dev/null
xcrun simctl launch --terminate-running-process "$phone" "$bundle" -testLocalPlugins "$@"
# The simulator can spend several minutes preparing the offline clip before the playback checks.
for ((n=0; n<300; n++)); do
  if grep -qE '^(FAIL|PASS)' "$report"; then break; fi
  sleep 2
done
cat "$report"
if ! grep -q '^PASS$' "$report"; then
  if ! grep -q '^FAIL' "$report"; then
    echo "Timed out waiting for the simulator playback report after $((n * 2)) seconds" >&2
  fi
  system_profiler SPAudioDataType
  xcrun simctl spawn "$phone" log show --last 2m --style compact \
    --predicate 'process == "YuanyuanTV" OR ((process == "mediaserverd" OR process == "coreaudiod") AND (messageType == error OR messageType == fault))' | tail -100
  exit 1
fi
if [[ ${1:-} == -offlineAudio ]]; then
  grep -q '^offline audio decoded ' "$report"
fi
grep -q '^live playlist$' "$report"
grep -q '^chart fallback fan-home$' "$report"
grep -q '^chart fallback fan-first$' "$report"
grep -q '^public chart preview and reuse$' "$report"
grep -q '^shared poster cancellation$' "$report"
grep -q '^drive compatibility frame$' "$report"
grep -q '^drive remux handoff$' "$report"
grep -q '^drive front index received$' "$report"
grep -qE '^drive AVC3 (repackaged|native)$' "$report"
grep -q '^drive HEVC frame$' "$report"
grep -q '^drive HEVC repackaged$' "$report"
grep -q '^drive resumed with one opening range$' "$report"
grep -q '^drive missing picture recovered$' "$report"
grep -q '^automatic drive native recovery$' "$report"
for step in 'native first frame' 'native seek frame' 'native reconnect without plugin replay' \
  'native lost picture muted' 'automatic mpv recovery' \
  'mpv seek frame' 'mpv lost picture muted' 'picture failure stopped' 'mpv drive frame' 'mpv HLS frame'; do
  grep -Fqx "$step" "$report"
done
test "$(grep -Fxc 'mpv session released' "$report")" = 2
grep -q '^mpv audio and video$' "$report"
grep -q '^mpv audio without video muted$' "$report"
grep -q '^mpv audio without video stopped$' "$report"
grep -q '^live and settings$' "$report"
grep -q '^player-live playing$' "$report"
grep -q '^ordered library writes$' "$report"
grep -q '^Java frame$' "$report"
grep -q '^JavaScript frame$' "$report"
grep -Fqx 'Python, CatPawOpen and gateway' "$report"
grep -q '^HLS frame$' "$report"
grep -q '^HLS playlist fetched once$' "$report"
grep -Fqx 'current episode prepared once, adapter reused' "$report"
grep -Fqx 'next episode resolved only after completion' "$report"
for route in plain guarded retry refused html; do
  grep -q "^HLS $route frame$" "$report"
done
grep -q '^HLS recovered frame ' "$report"
grep -q '^index$' "$report"
grep -q '^cross-site$' "$report"
grep -q '^30 JAR stations ' "$report"
grep -q '^episode layout ' "$report"
grep -q '^search layout$' "$report"
grep -q '^player layout$' "$report"
grep -q '^player-portrait playing$' "$report"
grep -q '^player-landscape playing$' "$report"
grep -q '^player frame 1 ' "$report"
grep -q '^player frame 2 ' "$report"
mkdir -p build/Previews
cp "$sandbox/Documents/"{home,live,settings,search-320,search-740,search-tabs,skip,player-portrait,player-landscape,player-live}.png build/Previews/
grep -q '^first uncached JAR ' "$report"
grep -q '^episode link during search ' "$report"
grep -q '^selected to playing ' "$report"
grep -q '^player screen episode 2 playing$' "$report"
grep -q '^skip positions ' "$report"
grep -q '^repeat search ' "$report"
grep -q '^cached hit with 31 slow sources and stop ' "$report"
grep -q '^supplemented poster ' "$report"
grep -q '^deferred home poster$' "$report"
grep -q '^Java poster$' "$report"
grep -q '^JavaScript poster$' "$report"
xcrun simctl terminate "$phone" "$bundle"
kill "$server"
wait "$server" || true
trap - EXIT
xcrun simctl launch "$phone" "$bundle" -testCachedHome
for ((n=0; n<40; n++)); do
  if grep -qE '^(FAIL|RESTART PASS)' "$report"; then break; fi
  sleep 1
done
tail -4 "$report"
grep -q '^failed refresh$' "$report"
grep -q '^clear cached media .* -> 0$' "$report"
grep -q '^RESTART PASS$' "$report"
xcrun simctl terminate "$phone" "$bundle"
# Restore only the simulator fixture. Its selected station is a plain M3U playlist.
library="$sandbox/Library/Application Support/library.json"
test ! -e "$library"
cp "$sandbox/Documents/test-library.json" "$library"
xcrun simctl launch "$phone" "$bundle" -testPluginWarmUp
for ((n=0; n<45; n++)); do
  if grep -qE '^(FAIL|WARM PASS)' "$report"; then break; fi
  sleep 1
done
tail -3 "$report"
grep -q '^WARM PASS$' "$report"
xcrun simctl terminate "$phone" "$bundle"

# Run only after the offline restart and warm-up checks have finished with their own library.
python3 Tests/Playback/server.py &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
results=$(mktemp -d "$PWD/build/navigation.XXXXXX")
xcodebuild -project YuanyuanTV.xcodeproj -scheme YuanyuanTV -configuration Debug \
  -destination "platform=iOS Simulator,id=$phone" -derivedDataPath "$PWD/build/Simulator" \
  -parallel-testing-enabled NO -only-testing:NavigationTests \
  -resultBundlePath "$results/tests.xcresult" test | tee "$results/navigation.log"
for name in testHistoryCategoriesAndSources testAVPlayerPortrait testAVPlayerLandscape testMPVPortrait testMPVLandscape; do
  grep -Fq "NavigationTests $name]' passed" "$results/navigation.log"
done
xcrun xcresulttool export attachments --path "$results/tests.xcresult" --output-path "$results/images"
python3 - "$results/images" <<'PY'
import json, shutil, sys
from pathlib import Path
images = Path(sys.argv[1])
for result in json.loads((images / "manifest.json").read_text()):
    for item in result["attachments"]:
        for name in ("home-drama", "sources-vod", "sources-live"):
            if item["suggestedHumanReadableName"].startswith(name):
                shutil.copyfile(images / item["exportedFileName"], Path("build/Previews") / (name + ".png"))
PY
