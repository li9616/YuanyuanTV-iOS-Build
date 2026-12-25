import Foundation

struct PlaybackSkip: Equatable, Sendable {
    var opening = 0
    var ending = 0

    // Match the TV app's limits, leaving room for the programme on short extras.
    static func limit(for duration: Double) -> Int {
        guard duration.isFinite, duration > 1 else { return 0 }
        let limit = duration < 900 ? 180.0 : duration < 1800 ? 360.0 : 600.0
        return Int(min(limit, (duration - 1) / 2))
    }

    func start(resume: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let intro = opening > 0 && opening <= Self.limit(for: duration) ? Double(opening) : 0
        guard resume.isFinite, resume < (end(duration: duration) ?? duration) else { return intro }
        return max(intro, resume)
    }

    struct EarlyResume {
        let seconds: Double
        let tolerance: Double

        func landed(at position: Double, target: Double) -> Bool {
            target == seconds && position.isFinite && position >= target - tolerance && position <= target + 0.5
        }
    }

    func earlyResume(_ seconds: Double, exact: Bool = false) -> EarlyResume? {
        guard seconds.isFinite, seconds > Double(opening) else { return nil }
        return EarlyResume(seconds: seconds, tolerance: exact ? 0 : min(5, seconds / 3, seconds - Double(opening)))
    }

    func end(duration: Double) -> Double? {
        guard ending > 0, ending <= Self.limit(for: duration) else { return nil }
        return duration - Double(ending)
    }

    // Never put a signed URL, a file bookmark or a raw site identifier in preferences.
    private static func key(_ id: Listing.ID) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard var bytes = try? encoder.encode(id.origin) else { return nil }
        bytes.append(contentsOf: id.movie.utf8)
        let digest = bytes.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return "playbackSkip.v1.\(digest)"
    }

    static func load(for id: Listing.ID, defaults: UserDefaults = .standard) -> Self {
        guard let key = key(id), let values = defaults.array(forKey: key) as? [Int],
            values.count == 2, values.allSatisfy({ (0...600).contains($0) })
        else { return Self() }
        return Self(opening: values[0], ending: values[1])
    }

    func save(for id: Listing.ID, defaults: UserDefaults = .standard) {
        guard let key = Self.key(id) else { return }
        if self == Self() {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set([opening, ending], forKey: key)
        }
    }
}
