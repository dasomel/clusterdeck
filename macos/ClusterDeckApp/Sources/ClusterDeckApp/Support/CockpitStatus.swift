import Foundation

/// The second line of a menu-bar cluster row: the live step, else the last result, else the health.
struct CockpitStatus: Hashable, Sendable {
    var text: String
    var running: Bool

    static func derive(connecting: Bool, testing: Bool, step: String?, outcome: ConnectOutcome?,
                       health: MenuBarHealth, lastVerified: String?, now: Date = Date()) -> CockpitStatus {
        if connecting { return .init(text: step ?? "Connecting…", running: true) }
        if testing { return .init(text: "Testing…", running: true) }
        switch outcome {
        case .success: return .init(text: "Connected", running: false)
        case .warning: return .init(text: "Connected with warnings", running: false)
        case .failed: return .init(text: "Connect failed", running: false)
        case nil: break
        }
        var text = health.label.prefix(1).uppercased() + health.label.dropFirst()
        if let lastVerified, !lastVerified.isEmpty {
            text += " · verified \(Format.relativeTime(lastVerified, now: now))"
        }
        return .init(text: text, running: false)
    }

    /// "2 healthy · 1 unreachable" for the popover header.
    static func summary(_ all: [MenuBarHealth]) -> String {
        [MenuBarHealth.failing, .warning, .unknown, .healthy].compactMap { level in
            let n = all.filter { $0 == level }.count
            return n == 0 ? nil : "\(n) \(level.label)"
        }.joined(separator: " · ")
    }
}
