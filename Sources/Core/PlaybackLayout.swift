struct PlaybackLayout: Equatable, Sendable {
    private(set) var forcedWide: Bool?
    private(set) var lockedWide: Bool?

    var isLocked: Bool { lockedWide != nil }

    func isWide(windowIsWide: Bool) -> Bool {
        lockedWide ?? forcedWide ?? windowIsWide
    }

    mutating func toggleLandscape(windowIsWide: Bool = false, split: Bool = false) {
        guard !isLocked else { return }
        forcedWide = forcedWide == nil ? (split || !windowIsWide) : nil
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

struct EpisodeGroups: Sendable {
    let titles: [String]
    let live: Bool
    private let order: [Int]
    private let bySeason: [Int: [Int]]
    let seasons: [Int]

    init(_ titles: [String], live: Bool = false) {
        self.titles = titles
        self.live = live
        let numbers = live ? [] : titles.map(EpisodeNumber.init)
        // Keep source order for specials, mixed season labels and duplicate numbers.
        func ordered(_ indices: [Int]) -> [Int] {
            let known = indices.compactMap { numbers[$0] }
            guard known.count == indices.count, Set(known).count == indices.count,
                known.allSatisfy({ $0.season == nil }) || known.allSatisfy({ $0.season != nil })
            else { return indices }
            return indices.sorted {
                guard let a = numbers[$0], let b = numbers[$1] else { return false }
                return (a.season ?? 0, a.number) < (b.season ?? 0, b.number)
            }
        }
        let indices = Array(titles.indices)
        order = live ? indices : ordered(indices)
        var groups = [Int: [Int]]()
        for (index, number) in numbers.enumerated() {
            if let season = number?.season { groups[season, default: []].append(index) }
        }
        bySeason = groups.mapValues(ordered)
        seasons = groups.keys.sorted()
    }

    var first: Int? { order.first }

    func next(after index: Int) -> Int? {
        guard let current = order.firstIndex(of: index), current + 1 < order.count else { return nil }
        return order[current + 1]
    }

    func indices(season: Int?, reversed: Bool) -> [Int] {
        let result = season.map { bySeason[$0] ?? [] } ?? order
        return reversed && !live ? Array(result.reversed()) : result
    }
}

struct HoldSpeed: Equatable {
    let rate: Float
    let locked: Bool

    init(horizontal: Double, vertical: Double) {
        let steps = (horizontal / 30).rounded()
        rate = Float(min(3, max(0.5, 2 + steps * 0.25)))
        locked = vertical <= -48
    }
}
