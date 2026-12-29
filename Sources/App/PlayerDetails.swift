import SwiftUI

struct PlayerDetails: View {
    @EnvironmentObject private var store: AppStore
    let title: String
    let source: String
    let route: PlaybackRoute?
    let media: String
    let groups: EpisodeGroups
    let index: Int
    @Binding var reversed: Bool
    let choose: (Int) -> Void
    let sources: (UUID?) -> Void
    let lines: () -> Void
    let information: () -> Void
    @State private var expanded = false

    var body: some View {
        let queue = groups.titles
        let isLive = groups.live
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 0)
                        if let listing = route?.listing { favorite(listing) }
                    }
                    if queue.indices.contains(index), queue[index] != title {
                        Label(queue[index], systemImage: isLive ? "dot.radiowaves.left.and.right" : "play.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("正在播放，\(queue[index])")
                    }
                    if !media.isEmpty {
                        Button(action: information) {
                            HStack(spacing: 6) {
                                Text(media).fixedSize(horizontal: false, vertical: true)
                                Image(systemName: "info.circle")
                            }
                            .font(.footnote).foregroundStyle(.secondary).frame(minHeight: 44)
                        }.buttonStyle(.plain).accessibilityHint("查看播放信息")
                    }
                }
                if let route, let station = route.station {
                    RouteButtons(route: route, station: station, sources: sources, lines: lines)
                } else if !source.isEmpty {
                    Text(source).font(.footnote).foregroundStyle(.secondary)
                }
                if queue.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Text(isLive ? "频道" : "选集").font(.headline).accessibilityAddTraits(.isHeader)
                            Text(isLive ? "共 \(queue.count) 台" : "共 \(queue.count) 集")
                                .font(.footnote).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            if !isLive { EpisodeOrder(reversed: $reversed) }
                            if let next = groups.next(after: index) {
                                Button {
                                    choose(next)
                                } label: {
                                    Label(isLive ? "下一台" : "下一集", systemImage: "forward.end.fill")
                                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                                }
                            }
                        }
                        EpisodeList(groups: groups, selected: index, reversed: reversed, choose: choose)
                    }
                }
                if let movie = route?.listing.movie, !movie.summary.isEmpty {
                    Divider()
                    Text("影片简介").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(movie.summary).font(.subheadline).foregroundStyle(.secondary)
                        .lineSpacing(4).lineLimit(expanded ? nil : 5).fixedSize(horizontal: false, vertical: true)
                    if movie.summary.count > 80 {
                        Button(expanded ? "收起介绍" : "展开介绍") { expanded.toggle() }
                            .font(.subheadline).frame(minHeight: 44)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cinemaBackground()
    }

    private func favorite(_ listing: Listing) -> some View {
        let saved = store.library.favorites.contains { $0.id == listing.id }
        return Button {
            store.change { $0.toggleFavorite(listing) }
        } label: {
            Image(systemName: saved ? "bookmark.fill" : "bookmark")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(saved ? "取消收藏" : "收藏")
        .disabled(!saved && !store.library.isAvailable(listing.origin))
    }
}

struct RouteButtons: View {
    @EnvironmentObject private var store: AppStore
    let route: PlaybackRoute
    let station: Station
    let sources: (UUID?) -> Void
    let lines: () -> Void

    var body: some View {
        let feedID = route.listing.origin.feedID
        let feeds = store.library.feeds.filter { feed in
            feed.stations(for: .vod).contains { $0.id != station.id && $0.canSearch }
        }
        HStack(spacing: 8) {
            Menu {
                Button("全部订阅") { sources(nil) }
                ForEach(feeds) { feed in
                    Button(feed.name) { sources(feed.id) }
                }
            } label: {
                chip("订阅", store.library.feeds.first(where: { $0.id == feedID })?.name ?? "全部")
            }
            .disabled(feeds.isEmpty)
            Button {
                sources(feeds.contains { $0.id == feedID } ? feedID : nil)
            } label: {
                chip("站源", station.name)
            }
            .disabled(feeds.isEmpty)
            Button(action: lines) { chip("线路", route.line.name) }
        }
        .buttonStyle(.plain)
    }

    private func chip(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(Color.accentColor)
            }
            Text(value.isEmpty ? label : value).font(.subheadline.weight(.medium)).lineLimit(2)
                .minimumScaleFactor(0.9).truncationMode(.middle)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8).padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("切换\(label)")
        .accessibilityValue(value)
    }
}

struct EpisodePicker: View {
    let groups: EpisodeGroups
    let index: Int?
    let reversed: Bool
    let choose: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                EpisodeList(groups: groups, selected: index, reversed: reversed, choose: choose)
                    .padding()
            }
            .onAppear { if let index { proxy.scrollTo(index, anchor: .center) } }
        }
    }
}
