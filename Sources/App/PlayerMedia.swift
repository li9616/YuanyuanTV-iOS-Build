import AVFoundation
import SwiftUI

enum PlayerFraming: String, CaseIterable, Hashable, ViewModifier {
    case fit = "原始比例"
    case fill = "填充裁剪"
    case stretch = "拉伸铺满"
    case wide = "16:9"
    case classic = "4:3"

    var gravity: AVLayerVideoGravity {
        switch self {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        default: return .resize
        }
    }

    var aspect: CGFloat? {
        switch self {
        case .wide: return 16 / 9
        case .classic: return 4 / 3
        default: return nil
        }
    }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let width = aspect.map { min(size.width, size.height * $0) } ?? size.width
            let height = aspect.map { min(size.height, size.width / $0) } ?? size.height
            content.frame(width: width, height: height)
                .clipped()
                .position(x: size.width / 2, y: size.height / 2)
        }
    }
}

struct PlayerMedia {
    var width: Int?
    var height: Int?
    var video: String?
    var audio: String?
    var hdr: String?
    var hardware: String?
    var drops: Int?

    var size: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }

    var badge: String {
        [size, hdr].compactMap { $0 }.joined(separator: " · ")
    }

    var summary: String {
        [size, video, hdr].compactMap { $0 }.joined(separator: " · ")
    }

    @MainActor static func native(_ item: AVPlayerItem) async -> Self {
        var result = Self()
        let size = item.presentationSize
        result.width = Int(exactly: size.width.rounded())
        result.height = Int(exactly: size.height.rounded())
        for track in item.tracks where track.isEnabled {
            guard !Task.isCancelled, let asset = track.assetTrack, [.video, .audio].contains(asset.mediaType),
                let formats = try? await asset.load(.formatDescriptions), let format = formats.first
            else { continue }
            let code = CMFormatDescriptionGetMediaSubType(format)
            let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
            guard bytes.allSatisfy({ (32...126).contains($0) }) else { continue }
            let label = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if asset.mediaType == .audio {
                result.audio = label.uppercased()
                continue
            }
            switch label {
            case "hvc1", "hev1": result.video = "H.265"
            case "avc1", "avc3": result.video = "H.264"
            case "av01": result.video = "AV1"
            case "dvh1", "dvhe": result.video = "Dolby Vision"
            default: result.video = label.uppercased()
            }
            if let transfer = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
            {
                if transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String {
                    result.hdr = "HDR · PQ"
                }
                if transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String {
                    result.hdr = "HDR · HLG"
                }
            }
        }
        return result
    }
}

struct PlayerInformation: View {
    let engine: String
    let source: String
    let media: PlayerMedia
    let quality: String?
    let resolution: Double?
    let firstFrame: Double?
    let item: AVPlayerItem?
    let ahead: () -> Double
    @State private var dropped: Int?

    var body: some View {
        List {
            Section("当前播放") {
                LabeledContent("内核", value: engine)
                if !source.isEmpty { LabeledContent("来源", value: source) }
                if let quality, !quality.isEmpty { LabeledContent("站源标注", value: quality) }
                if let size = media.size { LabeledContent("画面尺寸", value: size) }
                if let video = media.video { LabeledContent("视频编码", value: video) }
                if let hdr = media.hdr { LabeledContent("动态范围", value: hdr) }
                if let audio = media.audio { LabeledContent("音频编码", value: audio) }
                if let hardware = media.hardware { LabeledContent("硬件解码", value: hardware) }
            }
            Section("播放表现") {
                if let resolution { LabeledContent("取链耗时", value: seconds(resolution)) }
                if let firstFrame { LabeledContent("起播总计", value: seconds(firstFrame)) }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    LabeledContent("已缓冲", value: seconds(ahead()))
                }
                if let count = media.drops ?? dropped {
                    LabeledContent("累计丢帧", value: String(count))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .task(id: item.map(ObjectIdentifier.init)) {
            guard let item else { return }
            while !Task.isCancelled {
                let count: Int? = await withCheckedContinuation { reply in
                    DispatchQueue.global(qos: .utility).async {
                        let logs = item.accessLog()?.events.compactMap { event -> Int? in
                            event.numberOfDroppedVideoFrames >= 0 ? event.numberOfDroppedVideoFrames : nil
                        }
                        reply.resume(returning: logs.flatMap { $0.isEmpty ? nil : $0.reduce(0, +) })
                    }
                }
                guard !Task.isCancelled else { return }
                dropped = count
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func seconds(_ value: Double) -> String { String(format: "%.2f 秒", value) }
}
