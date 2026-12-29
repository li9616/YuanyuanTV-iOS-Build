"""Serve local plugins, a header-protected poster, a playlist and the app's own clip."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from collections import Counter
import json
import os
import re
import time
import urllib.parse


class Handler(BaseHTTPRequestHandler):
    pan_queries = 0
    playlists = 0
    requests = Counter()

    def do_HEAD(self):
        self.do_GET()

    def gateway_authorized(self):
        return (self.headers.get("Authorization") == "Bearer fixture-only"
                and self.headers.get("X-Marco-Gateway-Protocol") == "marco-spider-gateway-v1"
                and not self.headers.get("Cookie"))

    def do_POST(self):
        if self.path != "/marco-gateway/v1/invoke" or not self.gateway_authorized():
            return self.send_error(403)
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 2048:
            return self.send_error(400)
        received = json.loads(self.rfile.read(size))
        if received != {
            "protocol": "marco-spider-gateway-v1", "action": "play",
            "site": {"type": 3, "key": "jar", "api": "csp_LocalVideo"},
            "params": {"id": "episode", "flag": "main"}
        }:
            return self.send_error(400)
        url = "http://127.0.0.1:18746/marco-gateway/v1/proxy?token=fixture-only&id=file"
        body = json.dumps({"ok": True, "data": {"parse": 0, "url": url}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        uri = urllib.parse.urlsplit(self.path)
        if self.path == "/marco-gateway/v1/health":
            if not self.gateway_authorized():
                return self.send_error(403)
            content = "application/json"
            body = b'{"ok":true,"protocol":"marco-spider-gateway-v1","deviceName":"Fixture"}'
        elif self.path == "/marco-gateway/v1/proxy?id=file":
            if self.headers.get("Authorization") != "Bearer fixture-only":
                return self.send_error(403)
            content = "application/vnd.apple.mpegurl"
            body = (b"#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n"
                    b"/gateway-segment.ts\n#EXT-X-ENDLIST\n")
        elif self.path == "/gateway-segment.ts":
            if self.headers.get("Authorization") or self.headers.get("Cookie"):
                return self.send_error(403)
            content = "video/mp2t"
            body = b"no pairing data"
        elif uri.path == "/hls-count":
            content = "application/json"
            body = json.dumps(Handler.requests).encode()
        elif uri.path == "/prepare":
            episode = urllib.parse.parse_qs(uri.query).get("play", [""])[0]
            Handler.requests["prepare/" + episode] += 1
            if episode != "current":
                return self.send_error(400)
            content = "application/json"
            body = b'{"parse":0,"url":"/prepare/current.m3u8"}'
        elif uri.path.startswith("/prepare/"):
            Handler.requests[uri.path[1:]] += 1
            if uri.path == "/prepare/current.m3u8":
                content = "application/vnd.apple.mpegurl"
                body = (b"#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:0\n"
                        + b"".join(f"#EXTINF:4.0,\n{n}.ts\n".encode() for n in range(5))
                        + b"#EXT-X-ENDLIST\n")
            elif re.fullmatch("/prepare/[0-4][.]ts", uri.path):
                content = "video/mp2t"
                body = Path(__file__).with_name("Opening.ts").read_bytes()
            else:
                return self.send_error(404)
        elif uri.path.startswith("/hls/") or re.fullmatch(r"/[\da-fA-F-]{36}/media", uri.path):
            plugin = uri.path.endswith("/media")
            target = urllib.parse.urlsplit(urllib.parse.parse_qs(uri.query)["url"][0]) if plugin else uri
            _, _, case, name = target.path.split("/")
            key = case + "/" + ("plugin" if plugin else name)
            Handler.requests[key] += 1
            if plugin:
                if self.headers.get("Origin") or self.headers.get("Authorization") or self.headers.get("Cookie"):
                    return self.send_error(403)
                if case not in ("refused", "html", "stall"):
                    return self.send_error(503)
            elif case == "guarded":
                if (self.headers.get("Origin") != "https://watch.example"
                        or self.headers.get("Referer") != "https://watch.example/"
                        or self.headers.get("User-Agent") != "Tide"):
                    return self.send_error(403)
            if name == "index.m3u8" and target.query != "sign=a%2Bb+c%3D&k=1&k=2":
                return self.send_error(400)
            content = "application/vnd.apple.mpegurl"
            if not plugin and case == "refused":
                return self.send_error(403)
            if case == "retry" and name == "index.m3u8" and Handler.requests[key] == 1:
                return self.send_error(502)
            if not plugin and case == "html":
                content = "text/html"
                body = b"<html>not a playlist</html>"
            elif name == "Opening.ts":
                if case == "stall":
                    time.sleep(18)
                    return
                content = "video/mp2t"
                body = Path(__file__).with_name("Opening.ts").read_bytes()
            elif case == "guarded" and name == "index.m3u8":
                body = b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=256000\nstream.m3u8\n"
            else:
                if case == "cancel":
                    time.sleep(2)
                segment = b"/Opening.ts" if plugin else b"Opening.ts"
                body = (b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n"
                        b"#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:4.0,\n" + segment + b"\n#EXT-X-ENDLIST\n")
        elif uri.path == "/navigation":
            category = urllib.parse.parse_qs(uri.query).get("t", [""])[0]
            if category == "film":
                time.sleep(1.5)
            title = {"": "首页推荐", "film": "电影专栏", "series": "剧集专栏"}[category]
            content = "application/json"
            body = json.dumps({
                "class": [{"type_id": "film", "type_name": "热播电影"},
                          {"type_id": "series", "type_name": "热播剧集"}],
                "list": [{"vod_id": "same-id", "vod_name": title}],
            }).encode()
        elif self.path == "/source.json":
            body = b"""{"spider":"./local.jar","sites":[
              {"key":"jar","name":"Java","type":3,"api":"csp_LocalVideo"},
              {"key":"js","name":"JavaScript","type":3,"api":"./local.js"},
              {"key":"index","name":"Index","type":3,"api":"./index.js","indexs":1,"searchable":0},
              {"key":"broken","name":"Broken","type":1,"api":"./unavailable"},
              {"key":"fast","name":"Pan","type":3,"api":"csp_S_zpsGuard","quickSearch":0,
               "ext":{"siteUrl":"http://127.0.0.1:18746/"}},
              {"key":"slow","name":"Slow","type":1,"api":"./slow"}
            ],"lives":[{"name":"Live","url":"./local.m3u","ua":"LocalVideo"}]}"""
            content = "application/json"
        elif self.path == "/index.js":
            body = """
                export default {
                    init() {},
                    home() {return {list: [
                        {vod_name: "潮汐 三体", vod_pic: "http://127.0.0.1:18746/cover.jpg@Referer=https://poster.example/@User-Agent=LocalPoster"},
                        {vod_name: "潮汐 三体"},
                        {vod_id: "folder", vod_name: "合集", vod_tag: "folder"}
                    ]};}
                };
            """.encode()
            content = "application/javascript"
        elif uri.path == "/shared-cover.jpg":
            Handler.requests[self.path] += 1
            if Handler.requests[self.path] > 1:
                return self.send_error(409)
            time.sleep(0.3)
            body = Path("Resources/Assets.xcassets/Tide.imageset/Tide.jpg").read_bytes()
            content = "image/jpeg"
        elif self.path == "/cover.jpg":
            if (self.headers.get("Referer") != "https://poster.example/"
                    or self.headers.get("User-Agent") != "LocalPoster"):
                return self.send_error(403)
            body = Path("Resources/Assets.xcassets/Tide.imageset/Tide.jpg").read_bytes()
            content = "image/jpeg"
        elif self.path.startswith("/api/search?"):
            Handler.pan_queries += 1
            if Handler.pan_queries > 1:
                return self.send_error(503)
            query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            if query.get("kw") != ["潮汐 三体"] or query.get("cloud_types") != ["quark,uc,baidu,aliyun"]:
                return self.send_error(400)
            body = b'{"code":0,"data":{"merged_by_type":{"uc":[{"url":"https://drive.uc.cn/s/test","note":"Tide"}]}}}'
            content = "application/json"
        elif self.path == "/delayed-cover" or self.path.startswith("/delayed-cover?"):
            args = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
            if "ids" in args:
                time.sleep(1.5)
                body = b'{"list":[{"vod_id":"film","vod_name":"Tide","vod_pic":"/cover.jpg"}]}'
            else:
                body = b'{"list":[{"vod_id":"film","vod_name":"Tide"}]}'
            content = "application/json"
        elif self.path.startswith("/slow?"):
            time.sleep(2)
            body = b'{"list":[]}'
            content = "application/json"
        elif self.path.startswith("/unavailable"):
            return self.send_error(503)
        elif self.path == "/local.m3u":
            if self.headers.get("User-Agent") != "LocalVideo":
                return self.send_error(403)
            body = (
                '#EXTM3U\n#EXTINF:-1 group-title="试播",Tide\n./Tide.mp4\n'
                '#EXTINF:-1 group-title="纪录",海洋纪实\n./live/main.m3u8\n'
                '#EXTINF:-1 group-title="纪录",海洋纪实\n./live/backup.m3u8\n'
                '#EXTINF:-1 group-title="纪录",地理频道\n./live/world.m3u8\n'
                '#EXTINF:-1 group-title="综合",城市生活\n./live/city.m3u8\n'
                '#EXTINF:-1 group-title="综合",今日新闻\n./live/news.m3u8\n'
                '#EXTINF:-1 group-title="体育",体育赛事\n./live/sport.m3u8\n'
                '#EXTINF:-1 group-title="音乐",古典音乐\n./live/music.m3u8\n'
            ).encode()
            content = "audio/x-mpegurl"
        elif uri.path.startswith("/live/"):
            if self.headers.get("User-Agent") != "LocalVideo":
                return self.send_error(403)
            if uri.path.endswith(".m3u8"):
                first = int(time.monotonic() // 4)
                content = "application/vnd.apple.mpegurl"
                body = (f"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n"
                        f"#EXT-X-MEDIA-SEQUENCE:{first}\n"
                        + "".join(f"#EXT-X-DISCONTINUITY\n#EXTINF:4.0,\n{n}.ts\n"
                                  for n in range(first, first + 6))).encode()
            elif uri.path.endswith(".ts"):
                content = "video/mp2t"
                body = Path(__file__).with_name("Opening.ts").read_bytes()
            else:
                return self.send_error(404)
        elif self.path in ("/local.jar", "/local.js"):
            body = Path(__file__).with_name(self.path[1:]).read_bytes()
            content = "application/javascript" if self.path.endswith(".js") else "application/java-archive"
        elif self.path == "/test/media?do=m3u8&seg=1":
            if self.command == "GET":
                Handler.playlists += 1
            time.sleep(0.4)
            body = (b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n"
                    b"#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:4.0,\n/Opening.ts\n#EXT-X-ENDLIST\n")
            content = "application/vnd.apple.mpegurl"
        elif self.path == "/Opening.ts":
            time.sleep(0.8)
            body = Path(__file__).with_name("Opening.ts").read_bytes()
            content = "video/mp2t"
        elif self.path == "/playlist-count":
            body = str(Handler.playlists).encode()
            content = "text/plain"
        elif self.path in ("/remux-avc3.mp4", "/remux-hevc-ts.m3u8", "/remux-hevc-ts-0.ts", "/remux-hevc-ts-1.ts"):
            fixture = Path("build/tvbox-silicon/Tests/TVCoreTests/Fixtures") / self.path[1:]
            body = fixture.read_bytes()
            content = {".mp4": "video/mp4", ".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t"}[fixture.suffix]
        elif self.path == "/test/drive/front.mp4":
            # Extend the fast-start clip to four chunks without moving its index.
            body = Path("Resources/Tide.mp4").read_bytes()
            padding = (8 << 20) - len(body)
            body += padding.to_bytes(4, "big") + b"free" + bytes(padding - 8)
            content = "video/mp4"
        elif self.path in ("/Tide.mp4", "/drive.mp4", "/test/drive/delayed.mp4"):
            if self.path == "/test/drive/delayed.mp4":
                if not Handler.requests["delayed"]:
                    Handler.requests["delayed"] += 1
                    time.sleep(1)
            elif self.headers.get("X-Player") != "LocalVideo":
                return self.send_error(403)
            if self.path == "/drive.mp4" and self.command == "GET" and self.headers.get("Range", "").startswith("bytes=0-"):
                Handler.requests["drive-start"] += 1
            body = Path(os.environ.get("YY_TEST_CLIP", "Resources/Tide.mp4")).read_bytes()
            content = "video/mp4"
        else:
            return self.send_error(404)
        interval = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if interval:
            start = int(interval[1])
            end = min(int(interval[2] or len(body) - 1), len(body) - 1)
            if start > end:
                return self.send_error(416)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(body)}")
            body = body[start:end + 1]
        else:
            self.send_response(200)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", content)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command == "GET":
            self.wfile.write(body)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 18746), Handler).serve_forever()
