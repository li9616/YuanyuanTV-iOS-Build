struct PlaybackTimeline {
    let duration: Double

    init?(duration: Double, end: Double? = nil) {
        guard duration.isFinite, duration > 0 else { return nil }
        if let end, end > 0, end < duration {
            self.duration = end
        } else {
            self.duration = duration
        }
    }

    func position(fraction: Double) -> Double {
        min(1, max(0, fraction)) * duration
    }

    func countdown(at position: Double, rate: Float) -> Int? {
        guard position.isFinite, rate.isFinite, rate > 0 else { return nil }
        let left = (duration - position) / Double(rate)
        guard left > 0, left <= 5 else { return nil }
        return Int(left.rounded(.up))
    }

    func swipe(from position: Double, fraction: Double) -> Double {
        min(duration, max(0, position + fraction * min(120, duration)))
    }

    func doubleTap(from position: Double, fraction: Double) -> Double? {
        guard position.isFinite, (0...1).contains(fraction) else { return nil }
        if fraction < 1.0 / 3 { return max(0, min(position, duration) - 10) }
        if fraction > 2.0 / 3 { return min(duration, max(0, position) + 10) }
        return nil
    }
}

enum PlaybackLevel {
    case brightness(Double)
    case volume(Double)

    func adjusted(vertical: Double, height: Double) -> Double? {
        guard vertical.isFinite, height.isFinite, height > 0 else { return nil }
        switch self {
        case .brightness(let start): return min(1, max(0.05, start - vertical / height))
        case .volume(let start): return min(1, max(0, start - vertical / height))
        }
    }
}

struct PlaybackDrag {
    let start: Double
    private(set) var target: Double?

    init(start: Double, horizontal: Double, vertical: Double) {
        self.start = start
        if abs(horizontal) > abs(vertical), start.isFinite { target = start }
    }

    mutating func update(timeline: PlaybackTimeline, horizontal: Double, width: Double) {
        guard target != nil, width > 0 else { return }
        target = timeline.swipe(from: start, fraction: horizontal / width)
    }
}

// An in-flight seek finishes first. More drags replace its destination instead of queuing more work.
struct PlaybackSeeks {
    private(set) var target: Double?

    mutating func request(_ seconds: Double) -> Bool {
        guard seconds.isFinite, seconds >= 0 else { return false }
        let idle = target == nil
        target = seconds
        return idle
    }

    mutating func completed(_ seconds: Double) -> Double? {
        if target == seconds { target = nil }
        return target
    }
}
