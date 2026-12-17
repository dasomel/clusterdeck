import Foundation

struct AppSettings: Codable, Sendable, Hashable {
    /// Bundle id; nil = system default.
    var browser: String?
    var terminal: String?

    init(browser: String? = nil, terminal: String? = nil) { self.browser = browser; self.terminal = terminal }

    // Always send both keys (null = system default) so a cleared choice is persisted as cleared.
    private enum CodingKeys: String, CodingKey { case browser, terminal }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(browser, forKey: .browser)
        try c.encode(terminal, forKey: .terminal)
    }
}

struct AppChoice: Codable, Sendable, Hashable, Identifiable {
    var bundleId: String
    var name: String
    var path: String
    var id: String { bundleId }
}

struct InstalledApps: Codable, Sendable, Hashable {
    var browsers: [AppChoice]
    var terminals: [AppChoice]
}

struct AppInfo: Codable, Sendable, Hashable {
    var name: String
    var version: String
    var platform: String
}

/// ADR-0013. Wire format: `{"status":"up_to_date","current":..}` | `{"status":"available","version":..,"url":..}`
/// | `{"status":"failed","reason":..}`.
enum UpdateResult: Codable, Sendable, Hashable {
    case upToDate(current: String)
    case available(version: String, url: String)
    case failed(reason: String)

    private enum CodingKeys: String, CodingKey { case status, current, version, url, reason }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "up_to_date": self = .upToDate(current: try c.decode(String.self, forKey: .current))
        case "available":
            self = .available(version: try c.decode(String.self, forKey: .version), url: try c.decode(String.self, forKey: .url))
        default: self = .failed(reason: (try? c.decode(String.self, forKey: .reason)) ?? "Unknown update status")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .upToDate(let current):
            try c.encode("up_to_date", forKey: .status); try c.encode(current, forKey: .current)
        case .available(let version, let url):
            try c.encode("available", forKey: .status); try c.encode(version, forKey: .version); try c.encode(url, forKey: .url)
        case .failed(let reason):
            try c.encode("failed", forKey: .status); try c.encode(reason, forKey: .reason)
        }
    }
}
