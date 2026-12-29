#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
cd build/tvbox-silicon
test "$(git rev-parse HEAD)" = "$(cat "$root/scripts/tvbox-revision")"
bash "$root/scripts/prepare-mpv.sh"
bash "$root/scripts/prepare-script-hosts.sh"
cp "$root/scripts/TVCore.Package.swift" Package.swift
cp "$root/scripts/ScriptMirrors.swift" Sources/TVCore/
for file in BoundedHTTPData CloudStreams HLSProxy MediaRelay PlaybackRescue QuarkFiles EmbeddedNodeHost EmbeddedPythonHost CatPawOpen EmbeddedJarHost PluginWarmUp Catalog DoubanCatalog Network PluginLocator PluginDownloads MPVPlayer; do
  git show "HEAD:Sources/TVCore/$file.swift" > "Sources/TVCore/$file.swift"
done
patch -s -d Sources/TVCore -p1 < "$root/scripts/plugin-runtime.patch"
patch -s -d Sources/TVCore -p1 < "$root/scripts/media-opening.patch"
patch -s -d Sources/TVCore -p1 < "$root/scripts/drive-detail.patch"
# Start from the pinned file on both simulator and device builds.
git show HEAD:Sources/TVCore/ScriptRuntime.swift |
  sed '/^    static func perform(_ json: String, scope: ScriptRequestScope? = nil) throws -> String {$/,/^    }$/{
    /let racers = jar == nil/i\
        func send(_ request: URLRequest) throws -> Reply {
    /return try answer(result, request: request, options: options, cookies: jar?.storage)/i\
            return result\
        }\
        let result = try jar == nil && !stopsRedirects ? scriptRequest(request, send: send) : send(request)
  }' > Sources/TVCore/ScriptRuntime.swift
grep -q 'scriptRequest(request, send: send)' Sources/TVCore/ScriptRuntime.swift
patch -s -d Sources/TVCore -p1 < "$root/scripts/plugin-versions.patch"
patch -s -d Sources/TVCore -p1 < "$root/scripts/script-hosts.patch"
git show HEAD:Runtime/NodeHost/main.mjs > Runtime/NodeHost/main.mjs
patch -s -d Runtime/NodeHost -p1 < "$root/scripts/node-host.patch"
if grep -Fq '"cloudAccounts":' Sources/TVCore/EmbeddedNodeHost.swift || grep -Fq 'configFile' Runtime/NodeHost/main.mjs; then
  echo 'CatPawOpen must use subscription permissions and the pinned entry script.' >&2
  exit 1
fi
git show HEAD:Sources/TVMPV/include/TVMPV.h > Sources/TVMPV/include/TVMPV.h
patch -s -d Sources -p1 < "$root/scripts/mpv-playback.patch"
# Reuse the upstream view tree for plugin dialogs without importing its app, settings or debug UI.
{
  echo '// Adapted from jo32/tvbox-silicon App/SitesView.swift (GPL-3.0-only).'
  echo 'import SwiftUI'
  echo 'import TVCore'
  sed -n '/^private struct PluginWindowView: View {/,/^\/\/\/ The details the last few pushed video pages loaded/{ /^\/\/\/ The details the last few pushed video pages loaded/!p; }
    /^private extension PluginColor {/,/^}/p' App/SitesView.swift |
    sed 's/^private struct PluginWindowView/struct PluginWindowView/
         s/\.prominentButton()/\.buttonStyle(.borderedProminent)/
         s/PlatformImage(data:/UIImage(data:/'
} > ../PluginWindowView.swift
grep -q '^struct PluginWindowView:' ../PluginWindowView.swift
grep -q '^private extension PluginColor' ../PluginWindowView.swift
