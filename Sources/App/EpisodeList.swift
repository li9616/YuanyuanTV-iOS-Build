import SwiftUI

struct EpisodeOrder: View {
    @Binding var reversed: Bool

    var body: some View {
        Button {
            reversed.toggle()
        } label: {
            Label(reversed ? "倒序" : "正序", systemImage: "arrow.up.arrow.down")
                .font(.subheadline.weight(.medium)).frame(minHeight: 44)
        }
        .accessibilityHint(reversed ? "切换到正序" : "切换到倒序")
    }
}

struct EpisodeList: View {
    let groups: EpisodeGroups
    let selected: Int?
    var reversed = false
    let choose: (Int) -> Void
    @State private var browsing: Int?
    @State private var season: Int?

    var body: some View {
        let titles = groups.titles
        let order = groups.indices(season: season, reversed: reversed)
        let pages = EpisodePages(count: order.count)
        let current = selected.flatMap { order.firstIndex(of: $0) }
        let range = pages.range(containing: browsing ?? current ?? 0)
        VStack(alignment: .leading, spacing: 6) {
            if !groups.seasons.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach([nil as Int?] + groups.seasons.map(Optional.some), id: \.self) { number in
                            Button(number.map { "第\($0)季" } ?? "全部") {
                                season = number
                                browsing = nil
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .font(.subheadline.bold())
                            .foregroundStyle(season == number ? Color.accentColor : Color.secondary)
                            .accessibilityAddTraits(season == number ? .isSelected : [])
                        }
                    }
                }
            }
            if range.count < order.count {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(pages.starts), id: \.self) { start in
                                let end = pages.range(containing: start).upperBound
                                let active = range.lowerBound == start
                                Button {
                                    browsing = start
                                } label: {
                                    Text("\(start + 1)–\(end)")
                                        .font(.footnote.weight(.semibold).monospacedDigit())
                                        .padding(.horizontal, 10).frame(minWidth: 56, minHeight: 28)
                                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                        .background(active ? Color.accentColor.opacity(0.13) : .clear, in: Capsule())
                                        .frame(minHeight: 44).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("第 \(start + 1) 至 \(end) 项")
                                .accessibilityAddTraits(active ? .isSelected : [])
                                .id("page\(start)")
                            }
                        }
                    }
                    .onChange(of: range.lowerBound, initial: true) {
                        proxy.scrollTo("page\(range.lowerBound)", anchor: .center)
                    }
                }
            }
            EpisodeLayout {
                ForEach(Array(order[range]), id: \.self) { index in
                    let active = index == selected
                    Button {
                        choose(index)
                    } label: {
                        Text(titles[index])
                            .font(.subheadline.weight(.medium))
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .frame(minWidth: 58, minHeight: 44)
                            .foregroundStyle(active ? Color.accentColor : Color.primary)
                            .background(
                                active ? Color.accentColor.opacity(0.15) : .primary.opacity(0.075),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                            .overlay {
                                if active {
                                    RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.6))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(index)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
        .onChange(of: selected) {
            browsing = nil
            if current == nil { season = nil }
        }
        .onChange(of: reversed) { browsing = nil }
        .onChange(of: titles) {
            browsing = nil
            season = nil
        }
    }
}

private struct EpisodeLayout: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews, in: nil)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(width: bounds.width, subviews: subviews, in: bounds)
    }

    private func arrange(width: CGFloat?, subviews: Subviews, in bounds: CGRect?) -> CGSize {
        let limit = max(58, width ?? .infinity)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var bottom: CGFloat = 0
        var right: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > limit {
                size = subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
            }
            if x > 0, x + size.width > limit {
                x = 0
                y = bottom + spacing
            }
            if let bounds {
                subview.place(
                    at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), anchor: .topLeading,
                    proposal: ProposedViewSize(size))
            }
            right = max(right, x + size.width)
            bottom = max(bottom, y + size.height)
            x += size.width + spacing
        }
        return CGSize(width: limit.isFinite ? limit : right, height: bottom)
    }
}
