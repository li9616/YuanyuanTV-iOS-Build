import SwiftUI

struct SkipEditor: View {
    @Binding var skip: PlaybackSkip
    let position: Double
    let duration: Double

    private var limit: Int { PlaybackSkip.limit(for: duration) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                section("片头", value: $skip.opening, seconds: position, action: "用当前位置")
                section("片尾", value: $skip.ending, seconds: duration - position, action: "用剩余时长")
                Text(
                    limit > 0
                        ? "本站本剧各集共用。下次播放自动跳过片头，进入片尾时结束本集。每项最多 \(Double(limit).playTime)。"
                        : "当前视频没有可用时长，暂时无法设置片头片尾。"
                )
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
    }

    private func section(_ title: String, value: Binding<Int>, seconds: Double, action: String) -> some View {
        let current = value.wrappedValue
        let target = seconds.rounded()
        let allowed = target.isFinite && target > 0 && target <= Double(limit)
        // A short extra can share settings with longer episodes. Don't erase those settings by opening this view.
        let selection = Binding<Double>(
            get: { Double(min(limit, max(0, value.wrappedValue))) },
            set: { value.wrappedValue = min(limit, max(0, Int($0.rounded()))) }
        )
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Text(Double(current).playTime)
                    .font(.headline.monospacedDigit()).foregroundStyle(Color.accentColor)
                Spacer(minLength: 0)
                Button("清零") { value.wrappedValue = 0 }
                    .font(.subheadline).frame(minWidth: 44, minHeight: 44)
                    .disabled(current == 0)
                    .accessibilityLabel("\(title)清零")
            }
            HStack(spacing: 4) {
                adjustment("minus", label: "\(title)减少一秒") {
                    value.wrappedValue = max(0, min(limit, current - 1))
                }
                .disabled(limit == 0 || current == 0)
                Slider(value: selection, in: 0...Double(max(1, limit)), step: 1)
                    .disabled(limit == 0)
                    .accessibilityLabel("\(title)时长")
                    .accessibilityValue("\(current) 秒")
                adjustment("plus", label: "\(title)增加一秒") {
                    value.wrappedValue = min(limit, current + 1)
                }
                .disabled(current >= limit)
            }
            Button {
                if allowed { value.wrappedValue = Int(target) }
            } label: {
                Label("\(action) \(target.playTime)", systemImage: "scope")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .frame(minHeight: 44)
            }
            .disabled(!allowed)
            if current > limit {
                Text("本集较短，暂不应用这项设置。").font(.footnote).foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
        }
        .padding(.horizontal, 12)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private func adjustment(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.subheadline.weight(.bold))
                .frame(width: 30, height: 30)
                .background(.primary.opacity(0.09), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}
