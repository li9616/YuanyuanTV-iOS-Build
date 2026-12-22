import SwiftUI

struct PlayerDetails: View {
    let title: String
    let source: String
    let queue: [String]
    let index: Int
    let skip: PlaybackSkip
    let canEdit: Bool
    let isLive: Bool
    let choose: (Int) -> Void
    let edit: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            heading.fixedSize()
                            Spacer(minLength: 0)
                            origin.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            heading
                            origin
                        }
                    }
                    if queue.indices.contains(index), queue[index] != title {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: isLive ? "dot.radiowaves.left.and.right" : "play.fill")
                                .font(.caption)
                            Text(queue[index])
                                .font(.subheadline.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(Color.accentColor)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("正在播放，\(queue[index])")
                    }
                }
                if !isLive { skipButton }
                if queue.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        queueHeader
                        EpisodeList(titles: queue, selected: index, choose: choose)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cinemaBackground()
    }

    private var heading: some View {
        Text(title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var origin: some View {
        if !source.isEmpty {
            Text(source).font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var skipButton: some View {
        Button(action: edit) {
            HStack(spacing: 8) {
                Image(systemName: "scissors").foregroundStyle(Color.accentColor)
                Text("片头片尾").font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Group {
                    if skip == PlaybackSkip() {
                        Text("未设置")
                    } else {
                        Text("片头 \(Double(skip.opening).playTime) · 片尾 \(Double(skip.ending).playTime)")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 46)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canEdit)
    }

    private var queueHeader: some View {
        HStack(spacing: 8) {
            Text(isLive ? "频道" : "选集").font(.headline).accessibilityAddTraits(.isHeader)
            Text(isLive ? "共 \(queue.count) 台" : "共 \(queue.count) 集")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if index + 1 < queue.count {
                Button {
                    choose(index + 1)
                } label: {
                    Label(isLive ? "下一台" : "下一集", systemImage: "forward.end.fill")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                }
                .foregroundStyle(Color.accentColor)
            }
        }
        .frame(minHeight: 44)
    }
}

struct EpisodePicker: View {
    let queue: [String]
    let index: Int
    let choose: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                EpisodeList(titles: queue, selected: index, choose: choose)
                    .padding()
            }
            .onAppear { proxy.scrollTo(index, anchor: .center) }
        }
    }
}
