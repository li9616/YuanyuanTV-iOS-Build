import com.github.catvod.crawler.Spider;
import com.github.catvod.spider.LocalVideo;
import com.googlecode.dex2jar.ir.IrMethod;
import com.googlecode.dex2jar.ir.ts.UnSSATransformer;
import static com.googlecode.dex2jar.ir.expr.Exprs.*;
import static com.googlecode.dex2jar.ir.stmt.Stmts.*;
import org.json.JSONObject;
import tvbox.runtime.PluginSession;
import tvbox.runtime.CloudDriveBridge;
import tvbox.runtime.HttpDiagnostics;
import tvbox.runtime.SharedPluginRuntime;
import java.io.ByteArrayInputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

public final class HostSearch {
    public static void main(String[] args) throws Exception {
        var session = new PluginSession(new LocalVideo());
        var query = new JSONObject().put("wd", "Tide");
        for (String page : new String[]{"1", "2"}) {
            var result = new JSONObject(session.request(query.put("pg", page)));
            if (result.getJSONArray("list").length() != 1) throw new AssertionError("page " + page);
        }
        var playback = new PluginSession(new Spider() {
            @Override public String playerContent(String flag, String id, java.util.List<String> flags) {
                if (!flags.equals(java.util.List.of("first", "second"))) throw new AssertionError("Subscription flags");
                return "{}";
            }
        });
        playback.request(new JSONObject().put("play", "episode").put("_flags", "[\"first\",\"second\"]"));
        var pagedOnly = new PluginSession(new Spider() {
            @Override public String searchContent(String keyword, boolean quick, String page) { return "{\"page\":" + page + "}"; }
        });
        if (new JSONObject(pagedOnly.request(query.put("pg", "1"))).getInt("page") != 1)
            throw new AssertionError("Three-argument-only spider");
        checkStagedHome();
        checkBranchConversion();
        checkLazyResources(Path.of(args[1]), Path.of(args[0]).resolveSibling("cache with spaces"));
        checkStartupPort();
        checkDetailDuringSearch(Path.of(args[0]));
        checkIdleProxies();
        checkProxyFallback();
    }

    private static void checkStagedHome() throws Exception {
        var homes = new AtomicInteger();
        var recommendations = new AtomicInteger();
        var spider = new Spider() {
            @Override public String homeContent(boolean filter) {
                homes.incrementAndGet();
                return "{\"class\":[{\"type_id\":\"films\",\"type_name\":\"Films\"}],"
                    + "\"list\":[{\"vod_id\":\"base\",\"vod_name\":\"Base\"}]}";
            }
            @Override public String homeVideoContent() {
                recommendations.incrementAndGet();
                return "{\"list\":[{\"vod_id\":\"recommendation\",\"vod_name\":\"Recommended\"}]}";
            }
        };
        var session = new PluginSession(spider);
        String token = java.util.UUID.randomUUID().toString();
        var first = new JSONObject(session.request(new JSONObject().put("_homePreview", token)));
        if (!token.equals(first.optString("_moreHome")) || recommendations.get() != 0)
            throw new AssertionError("Home preview waited for recommendations");
        var completed = new JSONObject(session.request(new JSONObject().put("_homeContinue", token)));
        if (homes.get() != 1 || recommendations.get() != 1 || completed.has("_moreHome")
            || completed.getJSONArray("class").length() != 1
            || !"recommendation".equals(completed.getJSONArray("list").getJSONObject(0).getString("vod_id")))
            throw new AssertionError("Home continuation did not complete recommendations");
        var stale = new JSONObject(session.request(new JSONObject().put("_homeContinue", token + "-stale")));
        if (homes.get() != 2 || recommendations.get() != 2 || stale.has("_moreHome"))
            throw new AssertionError("Stale home continuation did not fall back");
        var empty = new PluginSession(new Spider() {
            @Override public String homeContent(boolean filter) { return "{}"; }
            @Override public String homeVideoContent() { return "{\"list\":[{\"vod_id\":\"only\"}]}"; }
        }, new IllegalStateException("partial init"));
        var only = new JSONObject(empty.request(new JSONObject().put("_homePreview", token)));
        if (only.has("_moreHome") || only.getJSONArray("list").length() != 1)
            throw new AssertionError("Empty home lost its recommendations");
    }

    private static void checkLazyResources(Path jar, Path cache) throws Exception {
        System.setProperty("tvbox.lazyDex", "true");
        try (var loader = new dalvik.system.DexClassLoader(jar.toString(), cache.toString(), "", HostSearch.class.getClassLoader())) {
            var type = loader.loadClass("com.github.catvod.spider.LocalVideo");
            if (type.getClassLoader() != loader) throw new AssertionError("Used host class instead of DEX fixture");
            var nested = loader.loadClass("com.github.catvod.spider.LocalVideo$Nested");
            if (nested.getEnclosingClass() != type)
                throw new AssertionError("Lost enclosing class metadata: " + nested.getEnclosingClass());
            if (!java.lang.reflect.Modifier.isStatic(nested.getModifiers()))
                throw new AssertionError("Lost static nested access: " + nested.getModifiers());
            String name = type.getName().replace('.', '/') + ".class";
            if (loader.findResource("missing.class") != null || loader.getURLs().length != 1)
                throw new AssertionError("Class lookup retains one open JAR per converted class");
            URL resource = loader.findResource(name);
            var resources = java.util.Collections.list(loader.findResources(name));
            if (resource == null || !resources.equals(java.util.List.of(resource))) throw new AssertionError("Lost converted resource");
            try (var stream = new java.io.DataInputStream(resource.openStream())) {
                if (stream.readInt() != 0xcafebabe) throw new AssertionError("Invalid class resource");
            }
        } finally { System.clearProperty("tvbox.lazyDex"); }
    }

    private static void checkStartupPort() throws Exception {
        for (int attempt = 0; attempt < 2; attempt++) {
            try {
                int port = com.github.catvod.Proxy.getPort();
                if (port < 9978 || port > 9999 || port != com.github.catvod.Proxy.getPort())
                    throw new AssertionError("Plugin Init must see a stable proxy port before the first source");
                var url = new URL("http://127.0.0.1:" + port + "/proxy?do=ck");
                try (var response = url.openConnection(java.net.Proxy.NO_PROXY).getInputStream()) {
                    if (!"ok".equals(new String(response.readAllBytes(), java.nio.charset.StandardCharsets.UTF_8)))
                        throw new AssertionError("Plugin Init cannot reach its proxy");
                }
            } finally { CloudDriveBridge.closeStandardPort(); }
        }
    }

    private static void checkDetailDuringSearch(Path jar) throws Exception {
        Path root = jar.resolveSibling("sessions");
        var input = new JSONObject().put("jar", jar.toString()).put("runtimeCache", root.toString())
            .put("api", "csp_LocalVideo").put("cache", root.resolve("chosen").toString())
            .put("key", "chosen").put("session", "chosen");
        var runtime = SharedPluginRuntime.open(input);
        try {
            checkWarmDuringSearch(runtime, input, root);
            checkTrimDuringProxyRecovery(runtime);
            runtime.request(input.put("params", new JSONObject().put("ids", "share")));
            for (int i = 0; i < 30; i++) {
                String key = "search-" + i;
                runtime.request(new JSONObject(input.toString()).put("key", key).put("session", key)
                    .put("cache", root.resolve(key).toString()).put("params", new JSONObject().put("wd", "Tide")));
            }
            var play = new JSONObject().put("play", "two").put("flag", "original").put("detailID", "video");
            var result = new JSONObject(runtime.request(input.put("params", play)));
            if (!result.optString("url").endsWith("Tide.mp4")) throw new AssertionError("Search evicted open detail");
            if (runtime.trim() != 24) throw new AssertionError("Unexpected session limit or incomplete trim");
        } finally { runtime.close(); }
    }

    private static void checkWarmDuringSearch(SharedPluginRuntime runtime, JSONObject input, Path root) throws Exception {
        var warm = new JSONObject(input.toString()).put("key", "busy-search").put("session", "busy-search")
            .put("cache", root.resolve("busy-search").toString()).put("params", new JSONObject().put("_warm", "true"));
        if (!"{}".equals(runtime.request(warm))) throw new AssertionError("Warm-up executed a plugin action");
        var started = new java.util.concurrent.atomic.AtomicLong();
        var search = new JSONObject(warm.toString()).put("params", new JSONObject().put("wd", "Tide")
            .put("_deadline", 10).put("_stopAt", (Object)started));
        var request = new FutureTask<>(() -> runtime.request(search));
        new Thread(request, "search-fixture").start();
        try {
            long limit = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
            while (started.get() == 0 && !request.isDone() && System.nanoTime() < limit) Thread.sleep(10);
            if (started.get() == 0 || request.isDone()) throw new AssertionError("Search did not start");
            if (!"{}".equals(runtime.request(warm)) || request.isDone()) throw new AssertionError("Warm-up queued behind search");
        } finally {
            request.get(10, TimeUnit.SECONDS);
        }
    }

    private static void checkTrimDuringProxyRecovery(SharedPluginRuntime runtime) throws Exception {
        var current = CloudDriveBridge.class.getDeclaredField("current");
        current.setAccessible(true);
        var bridge = (CloudDriveBridge)current.get(null);
        String address = bridge.rewriteAddress("proxy://do=file");
        var recovery = new FutureTask<>(() -> runtime.recoverProxy(address));
        var probe = new Thread(recovery, "proxy-recovery-fixture");
        synchronized (bridge) {
            // Pause at the listener lock. A trim must complete while the probe is still waiting.
            probe.start();
            long limit = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
            while (probe.getState() != Thread.State.BLOCKED && !recovery.isDone() && System.nanoTime() < limit) Thread.sleep(10);
            if (probe.getState() != Thread.State.BLOCKED) throw new AssertionError("Probe did not find the listener");
            var trim = new FutureTask<>(runtime::trim);
            new Thread(trim, "proxy-trim-fixture").start();
            if (trim.get(3, TimeUnit.SECONDS) != 0) throw new AssertionError("Trim closed a recovering listener");
        }
        if (!address.equals(recovery.get(5, TimeUnit.SECONDS))) throw new AssertionError("Proxy recovery failed");
        if (runtime.trim() != 1) throw new AssertionError("Recovery did not release its spider");
    }

    private static void checkIdleProxies() throws Exception {
        var cache = Files.createTempDirectory("idle-proxy-test");
        var server = CloudDriveBridge.class.getDeclaredField("server");
        server.setAccessible(true);
        try (var first = new CloudDriveBridge(cache); var second = new CloudDriveBridge(cache)) {
            var session = new PluginSession(new LocalVideo(), null, first);
            session.request(new JSONObject().put("wd", "Tide"));
            first.playback(new JSONObject().put("url", "https://example.org/video.mp4").toString());
            if (server.get(first) != null || server.get(second) != null)
                throw new AssertionError("Search or direct playback started a private proxy");
            var media = first.rewriteAddress("proxy://do=file");
            if (server.get(first) == null || second.recoverProxy(media) != null || server.get(second) != null)
                throw new AssertionError("Wrong proxy owner");
            ((com.sun.net.httpserver.HttpServer) server.get(first)).stop(0);
            if (!media.equals(first.recoverProxy(media))) throw new AssertionError("Proxy did not recover");
            var config = new JSONObject(second.extension("{\"Cloud-drive\":\"\"}", new JSONObject().put("quarkCookie", "test")));
            var address = config.getString("Cloud-drive");
            if (!address.equals(second.recoverProxy(address)) || first.recoverProxy(address) != null)
                throw new AssertionError("Configuration proxy was not isolated");
        } finally {
            CloudDriveBridge.closeStandardPort();
            Files.delete(cache);
        }
    }

    private static void checkBranchConversion() {
        var method = new IrMethod();
        var input = nLocal(0);
        var left = nLocal(1);
        var right = nLocal(2);
        var result = nLocal(3);
        method.locals.addAll(java.util.List.of(input, left, right, result));
        var alternate = nLabel();
        var join = nLabel();
        method.stmts.add(nIdentity(input, nParameterRef("I", 0)));
        method.stmts.add(nIf(nEq(input, nInt(0), "I"), alternate));
        method.stmts.add(nAssign(left, nInt(1)));
        var jump = nGoto(join);
        method.stmts.add(jump);
        method.stmts.add(alternate);
        method.stmts.add(nAssign(right, nInt(2)));
        method.stmts.add(join);
        method.stmts.add(nReturn(nAdd(input, result, "I")));
        join.phis = java.util.List.of(nAssign(result, nPhi(left, right)));
        method.phiLabels = java.util.List.of(join);
        new UnSSATransformer().transform(method);
        if (jump.getPre().getOp1() != result || jump.getPre().getOp2() != left
            || join.getPre().getOp1() != result || join.getPre().getOp2() != right)
            throw new AssertionError("Lost a branch when converting plugin code");
    }

    private static void checkDirectHeaders(CloudDriveBridge bridge, String url) throws Exception {
        var upstream = new HttpURLConnection(new URL("https://fixture.invalid/clip.mp4")) {
            public int getResponseCode() { return 206; }
            public String getHeaderField(String key) { return "Content-Range".equalsIgnoreCase(key) ? "bytes 0-1/4096" : null; }
            public boolean usingProxy() { return false; }
            public void disconnect() {}
            public void connect() { throw new AssertionError("Unexpected network access"); }
        };
        upstream.setRequestProperty("Range", "bytes=0-1");
        var release = new CountDownLatch(1);
        bridge.setProxy(params -> {
            HttpDiagnostics.responseCode(upstream);
            var body = new ByteArrayInputStream(new byte[]{7, 8}) {
                @Override public synchronized int read(byte[] bytes, int offset, int length) {
                    try { release.await(4, TimeUnit.SECONDS); }
                    catch (InterruptedException stopped) { Thread.currentThread().interrupt(); }
                    return super.read(bytes, offset, length);
                }
            };
            return new Object[]{206, "video/mp4", body, Map.of("Content-Range", "bytes 0-1/4096", "Content-Length", "2")};
        });
        try {
            String link = bridge.directMedia(url, true);
            if (link == null || !new JSONObject(link).getString("url").equals(upstream.getURL().toString()))
                throw new AssertionError("Known CDN link waited for the proxy body");
        } finally { release.countDown(); }
        bridge.setProxy(params -> {
            HttpDiagnostics.responseCode(upstream);
            return new Object[]{206, "video/mp4", new ByteArrayInputStream(new byte[]{7, 8}),
                Map.of("Content-Range", "bytes 0-1/8192", "Content-Length", "2")};
        });
        if (bridge.directMedia(url, true) != null) throw new AssertionError("Wrong file length accepted");
    }

    private static void checkProxyFallback() throws Exception {
        var cache = Files.createTempDirectory("proxy-test");
        try (var bridge = new CloudDriveBridge(cache)) {
            String url = CloudDriveBridge.getProxyUrlDo("file");
            checkDirectHeaders(bridge, url);
            var calls = new AtomicInteger();
            bridge.setProxy(params -> {
                calls.incrementAndGet();
                String range = "bytes=2048-2049".equals(params.get("range")) ? "bytes 2048-2049/4096" : "bytes 0-1/4096";
                return new Object[]{206, "video/mp4", new ByteArrayInputStream(new byte[]{7, 8}),
                    Map.of("Content-Range", range, "Content-Length", "2")};
            });
            long started = System.nanoTime();
            if (bridge.directMedia(url, true) != null) throw new AssertionError("Unexpected direct link");
            System.out.println("Proxy fallback " + (System.nanoTime() - started) / 1_000_000 + "ms requests=" + calls);
            if (calls.get() != 1) throw new AssertionError("Extra probe while opening");
            if (bridge.directMedia(url, false) != null || calls.get() != 3)
                throw new AssertionError("Renewal must also check the middle of a cached file");
            var connection = new java.net.URL(url).openConnection(java.net.Proxy.NO_PROXY);
            connection.setRequestProperty("Range", "bytes=0-1");
            try (var stream = connection.getInputStream()) {
                if (stream.read() != 7 || stream.read() != 8) throw new AssertionError("Lost proxy playback");
            }
            bridge.setProxy(params -> {
                Thread.sleep(2500);
                return null;
            });
            started = System.nanoTime();
            if (bridge.directMedia(url, true) != null) throw new AssertionError("Slow direct link");
            long elapsed = (System.nanoTime() - started) / 1_000_000;
            System.out.println("Slow proxy fallback " + elapsed + "ms");
            if (elapsed > 2200) throw new AssertionError("Waited for a stalled probe");
        } finally {
            CloudDriveBridge.closeStandardPort();
            Files.deleteIfExists(cache.resolve("proxy-active"));
            Files.delete(cache);
        }
    }
}
