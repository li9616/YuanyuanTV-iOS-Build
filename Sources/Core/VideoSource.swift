import Foundation

enum VideoSource: String, Codable, Sendable {
    case bili, dm84, rabbit, film360

    init?(plugin: String) {
        switch plugin.lowercased() {
        case "csp_bili", "csp_biliguard": self = .bili
        case "csp_dm84", "csp_dm84guard": self = .dm84
        case "csp_tuxiaobei": self = .rabbit
        case "csp_sp360", "csp_kan360": self = .film360
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .bili: return "哔哩哔哩"
        case .dm84: return "动漫巴士"
        case .rabbit: return "兔小贝"
        case .film360: return "360 影视"
        }
    }

    var api: URL {
        switch self {
        case .bili: return URL(string: "https://api.bilibili.com/")!
        case .dm84: return URL(string: "https://dm84.net/")!
        case .rabbit: return URL(string: "https://www.tuxiaobei.com/")!
        case .film360: return URL(string: "https://api.web.360kan.com/")!
        }
    }
}
