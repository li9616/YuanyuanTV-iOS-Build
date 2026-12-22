package com.github.catvod.spider;

import com.github.catvod.crawler.Spider;
import java.util.HashMap;
import java.util.List;

public final class LocalVideo extends Spider {
    public static final class Nested {
        public static final int VALUE = 1;
    }

    private boolean openedShare;
    private static final String LIST = "{\"class\":[{\"type_id\":\"films\",\"type_name\":\"Films\"}],\"list\":[{\"vod_id\":\"share\",\"vod_name\":\"Tide\",\"vod_pic\":\"http://127.0.0.1:18746/cover.jpg@Referer=https://poster.example/@User-Agent=LocalPoster\"}]}";
    private static final String EMPTY = "{\"list\":[]}";

    public String homeContent(boolean filter) {
        if ("fan-home".equals(siteKey)) throw new UnsupportedOperationException("unsupported home");
        if ("fan-first".equals(siteKey)) return "{\"class\":[{\"type_id\":\"films\",\"type_name\":\"Films\"}]}";
        return LIST;
    }
    public String homeVideoContent() { return EMPTY; }
    public String categoryContent(String type, String page, boolean filter, HashMap<String,String> ext) {
        if ("fan-first".equals(siteKey)) throw new UnsupportedOperationException("unsupported category");
        return "films".equals(type) && "2026".equals(ext.get("year")) ? LIST : EMPTY;
    }
    public String searchContent(String query, boolean quick) {
        if ("pending".equals(query))
            return "{\"hostAdmission\":\"pending\",\"list\":[{\"vod_id\":\"__host_pending__\",\"vod_name\":\"宿主验证未就绪，请稍候\"}]}";
        if (siteKey != null && siteKey.startsWith("busy-")) {
            try { Thread.sleep(2500); }
            catch (InterruptedException stopped) { Thread.currentThread().interrupt(); return EMPTY; }
        }
        return ("Tide".equals(query) || "潮汐 三体".equals(query)) ? LIST : EMPTY;
    }
    public String searchContent(String query, boolean quick, String page) {
        if ("1".equals(page)) throw new AssertionError("Page one must use Android TV's two-argument search");
        return "2".equals(page) ? LIST : EMPTY;
    }
    public String detailContent(List<String> ids) {
        openedShare = ids.contains("share");
        return openedShare
            ? "{\"list\":[{\"vod_id\":\"video\",\"vod_name\":\"Tide\",\"vod_play_from\":\"low$$$original\",\"vod_play_url\":\"Clip$first$$$One$one#Two$two\"}]}"
            : EMPTY;
    }
    public String playerContent(String flag, String id, List<String> flags) {
        return openedShare && "original".equals(flag) && "two".equals(id)
            ? "{\"parse\":0,\"url\":\"http://127.0.0.1:18746/Tide.mp4\",\"header\":{\"X-Player\":\"LocalVideo\"}}"
            : "{}";
    }
}
