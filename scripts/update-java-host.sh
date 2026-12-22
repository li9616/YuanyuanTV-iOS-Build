#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
src=$1
host=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Recompile the changed classes even when Actions restored an older Apple runtime.
cp "$src"/Runtime/JavaHost/src/main/java/tvbox/runtime/{InProcessHost,SharedPluginRuntime,NativeProbe,PluginSession,CloudDriveBridge,LazyDexArchive}.java "$work/"
cp "$src"/Runtime/JavaHost/src/main/java/com/googlecode/d2j/dex/Dex2jar.java "$work/"
cp "$src"/Runtime/JavaHost/src/main/java/com/googlecode/dex2jar/ir/ts/UnSSATransformer.java "$work/"
cp "$src"/Runtime/JavaHost/src/main/java/dalvik/system/DexClassLoader.java "$work/"
patch -s -d "$work" -p1 < scripts/java-host.patch
classpath="$host/host.jar:$host/lib/*"
javac --release 17 -proc:none -encoding UTF-8 -cp "$classpath" -d "$work/classes" "$work"/*.java
jar --update --file "$host/host.jar" -C "$work/classes" .
javac --release 17 -proc:none -encoding UTF-8 -cp "$classpath" -d "$work/test" Tests/Playback/{LocalVideo,HostSearch}.java
jar --create --file "$work/local.jar" -C "$work/test" com
java -cp "$work/test:$classpath" HostSearch "$work/local.jar" Tests/Playback/local.jar
