import SwiftUI

struct EpisodeList: View {
    let titles: [String]
    let selected: Int?
    let choose: (Int) -> Void
    @State private var browsing: Int?

    var body: some View {
        let pages = EpisodePages(count: titles.count)
        let range = pages.range(containing: browsing ?? selected ?? 0)
        VStack(alignment: .leading, spacing: 6) {
            if range.count < titles.count {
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
                ForEach(range, id: \.self) { index in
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
        .onChange(of: selected) { browsing = nil }
        .onChange(of: titles) { browsing = nil }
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
