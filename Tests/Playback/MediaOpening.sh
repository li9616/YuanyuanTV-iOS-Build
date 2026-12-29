#!/bin/bash
# Run the patched policies and a loopback-only transfer check without an Apple SDK.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
core="${1:-$here/../../build/tvbox-silicon/Sources/TVCore}"
out="${2:-$here/../../build/media-opening-check}"
mkdir -p "$out"
{
  echo 'import Foundation'
  sed -n '/^struct HLSReadAhead {$/,/^}$/p' "$core/HLSProxy.swift"
  echo 'enum CloudStreams {'
  sed -n '/^    static func indexRange(/,/^    }$/p' "$core/CloudStreams.swift"
  echo '}'
  echo 'extension CloudProbe {'
  sed -n -e '/^    private func fetchIndexEarly(/,/^    }$/p' \
    -e '/^    private func hasFrontIndex(/,/^    }$/p' \
    -e '/^    private func wake(/,/^    }$/p' "$core/CloudStreams.swift" |
    sed 's/^    private func /    func /'
  echo '}'
} > "$out/MediaOpeningPolicy.swift"
swiftc -swift-version 6 "$out/MediaOpeningPolicy.swift" "$here/MediaOpeningCheck.swift" -o "$out/check-media-opening"
"$out/check-media-opening"

{
  echo 'import Foundation'
  echo '#if canImport(FoundationNetworking)'
  echo 'import FoundationNetworking'
  echo '#endif'
  echo 'enum TVError: Error { case unsupported(String) }'
  sed -n '/^final class SegmentDelegate: /,/^}$/p; /^final class RelayUpstream: /,/^}$/p' "$core/MediaRelay.swift" |
    sed '/^    func urlSession(_ session: URLSession, didReceive challenge:/,/^    }/d'
  echo 'actor HLSProxy {'
  sed -n '/^    static let headLimit = /p; /^    static func startsPlaylist(/,/^    }/p;
    /^    private final class SegmentPool:/,/^    private func discard(/p' "$core/HLSProxy.swift" |
    sed '/^    private func discard(/d; /configuration.allowsConstrainedNetworkAccess/d;
      /configuration.allowsExpensiveNetworkAccess/d; s/^    private /    /'
  echo '}'
} > "$out/Segments.swift"
swiftc -swift-version 6 "$out/Segments.swift" "$core/MediaPayload.swift" "$here/SegmentCheck.swift" -o "$out/check-segments"
python3 -B - "$here" "$out/check-segments" <<'PY'
import os, subprocess, sys, threading
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from server import Handler, ThreadingHTTPServer

class Local(Handler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        try:
            super().do_GET()
        except (BrokenPipeError, ConnectionResetError):
            # The client deliberately cancels one transfer and a delayed request.
            if self.path not in ("/test/drive/front.mp4", "/test/drive/delayed.mp4"):
                raise

with ThreadingHTTPServer(("127.0.0.1", 0), Local) as server:
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        subprocess.run([str(Path(sys.argv[2]).resolve()), "http://127.0.0.1:%d" % server.server_port],
                       cwd=Path(sys.argv[1]).parents[1], check=True, timeout=20,
                       env=dict(os.environ, NO_PROXY="127.0.0.1", no_proxy="127.0.0.1"))
    finally:
        server.shutdown()
PY
