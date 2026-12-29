#!/bin/bash
# Inspect a staged Python runtime or the finished app, including CPython's .fwork links.
set -euo pipefail
cd "${1:?Expected the path of the built iOS app}"
require_files() {
  local item
  for item in "$@"; do
    [ -s "$item" ] || { echo "Missing script dependency $item" >&2; exit 1; }
  done
}
require_files PythonHost/host.py PythonHost/cancellation.py python/lib/python3.14/encodings/__init__.py \
  python/lib/python3.14/LICENSE.txt PythonHost/base/spider.py PythonHost/site-packages/pyquery/__init__.py \
  PythonHost/site-packages/requests/__init__.py PythonHost/site-packages/Crypto/Util/_raw_api.py \
  Frameworks/Python.framework/PrivacyInfo.xcprivacy
xcrun lipo Frameworks/Python.framework/Python -verify_arch arm64
for item in python/lib/python3.14/lib-dynload/_ssl*.fwork PythonHost/site-packages/lxml/etree*.fwork \
  PythonHost/site-packages/Crypto/Cipher/_raw_aes.*fwork; do
  require_files "$item"
  require_files "$(cat "$item")"
done
if [ "${2:-}" = python ]; then exit 0; fi
require_files NodeHost/main.mjs NodeHost/worker.mjs NodeHost/operations.mjs NodeHost/agents.mjs NodeHost/LICENSE.node \
  Frameworks/NodeMobile.framework/PrivacyInfo.xcprivacy
xcrun lipo Frameworks/NodeMobile.framework/NodeMobile -verify_arch arm64
