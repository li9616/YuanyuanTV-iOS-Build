#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
printf '%s\n' 'package com.github.catvod.crawler; public abstract class Spider { public String siteKey; }' > "$out/Spider.java"
javac --release 8 -d "$out" "$out/Spider.java" LocalVideo.java
"${D8:-d8}" --min-api 26 --output "$out" "$out"/com/github/catvod/spider/*.class
(cd "$out" && zip -q -X "$OLDPWD/local.jar" classes.dex)
unzip -tq local.jar
