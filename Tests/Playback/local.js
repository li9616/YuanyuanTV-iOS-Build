const list = {class: [{type_id: "films", type_name: "Films"}], list: [{vod_id: "share", vod_name: "Tide",
    vod_pic: "http://127.0.0.1:18746/cover.jpg@Referer=https://poster.example/@User-Agent=LocalPoster"}]};
export default {
    init() {},
    home() { return list; },
    category(type, page, filter, ext) { return type === "films" && ext.year === "2026" ? list : {}; },
    search(query) { return query === "Tide" || query === "潮汐 三体" ? list : {}; },
    detail(id) {
        if (id !== "share") return {};
        return {list: [{vod_id: "video", vod_name: "Tide", vod_play_from: "low$$$original",
                        vod_play_url: "Clip$first$$$One$one#Two$two"}]};
    },
    play(flag, id) {
        if (flag !== "original" || id !== "two") return {};
        return {parse: 0, url: "http://127.0.0.1:18746/Tide.mp4", header: {"X-Player": "LocalVideo"}};
    }
};
