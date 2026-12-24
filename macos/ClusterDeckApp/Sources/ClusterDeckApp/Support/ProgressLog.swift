import Foundation

/// Client side of the polled progress log: cursor, reset detection and stale-log rejection.
struct ProgressLog: Sendable {
    static let cap = 200

    private(set) var events: [ProgressEvent] = []
    private(set) var since = 0
    /// Events older than this belong to a previous operation whose log the core has not reset yet.
    var notBeforeMs: Int64 = 0

    /// Returns true when the core restarted the log (`next < since`): fetch again right away.
    @discardableResult
    mutating func apply(_ batch: ConnectProgress) -> Bool {
        if batch.next < since {
            since = 0
            events = []
            return true
        }
        let fresh = batch.events.filter { $0.tsMs >= notBeforeMs }
        if since == 0 && fresh.isEmpty && !batch.events.isEmpty { return false }
        let last = events.last?.seq ?? -1
        events.append(contentsOf: fresh.filter { $0.seq > last })
        if events.count > Self.cap { events.removeFirst(events.count - Self.cap) }
        since = batch.next
        return false
    }
}

extension ProgressStep {
    /// Short running label for compact places (menu bar, Overview).
    var shortLabel: String {
        switch self {
        case .resolve: "Resolving…"
        case .ssh: "SSH…"
        case .kubeconfig: "Kubeconfig…"
        case .verify: "Verifying…"
        case .dns: "DNS…"
        }
    }

    var systemImage: String {
        switch self {
        case .resolve: "magnifyingglass"
        case .ssh: "terminal"
        case .kubeconfig: "arrow.down.doc"
        case .verify: "checkmark.shield"
        case .dns: "globe"
        }
    }
}

extension ProgressEvent {
    var timeText: String { Format.formatTimeOnly(Date(timeIntervalSince1970: Double(tsMs) / 1000)) }

    static func copyText(_ events: [ProgressEvent]) -> String {
        events.map { "\($0.timeText) [\($0.step.rawValue)] \($0.state.rawValue) \($0.message)" }.joined(separator: "\n")
    }
}
