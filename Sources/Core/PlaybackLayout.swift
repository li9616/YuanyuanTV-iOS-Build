struct PlaybackLayout: Equatable, Sendable {
    private(set) var forcedWide: Bool?
    private(set) var lockedWide: Bool?

    var isLocked: Bool { lockedWide != nil }

    func isWide(windowIsWide: Bool) -> Bool {
        lockedWide ?? forcedWide ?? windowIsWide
    }

    mutating func toggleLandscape(windowIsWide: Bool = false) {
        guard !isLocked else { return }
        forcedWide = forcedWide == nil ? !windowIsWide : nil
    }

    mutating func lock(windowIsWide: Bool) {
        lockedWide = isWide(windowIsWide: windowIsWide)
    }

    mutating func unlock() {
        lockedWide = nil
    }

    // A scene can remain portrait even after a landscape request.
    func needsRotation(windowIsWide: Bool) -> Bool {
        isWide(windowIsWide: windowIsWide) != windowIsWide
    }
}

struct EpisodePages {
    let count: Int
    private let size = 50

    var starts: StrideTo<Int> { stride(from: 0, to: count, by: size) }

    func range(containing index: Int) -> Range<Int> {
        let start = (0..<count).contains(index) ? index / size * size : 0
        return start..<min(start + size, count)
    }
}
