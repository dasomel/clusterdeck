import Foundation

/// Ports of src/lib/format.ts.
enum Format {
    static let dash = "—"

    static func gib(_ bytes: Double?) -> String {
        guard let bytes else { return dash }
        return String(format: "%.1f GiB", bytes / pow(1024, 3))
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 B" }
        if bytes < 1024 { return "\(bytes) B" }
        return String(format: "%.1f KB", Double(bytes) / 1024)
    }

    /// One decimal at most, trailing ".0" dropped (JS `Number(n.toFixed(1))`).
    static func formatNum(_ n: Double?, suffix: String = "") -> String {
        guard let n else { return dash }
        let rounded = (n * 10).rounded() / 10
        if rounded == rounded.rounded() { return "\(Int(rounded))\(suffix)" }
        return "\(rounded)\(suffix)"
    }

    static func formatDisk(_ diskGib: Double?, _ diskUsedGib: Double?) -> String {
        guard let diskGib else { return dash }
        if let used = diskUsedGib { return "\(formatNum(used)) / \(formatNum(diskGib)) GiB" }
        return "\(formatNum(diskGib)) GiB"
    }

    static func count(_ n: Int, _ singular: String, plural: String? = nil) -> String {
        "\(n) \(n == 1 ? singular : (plural ?? "\(singular)s"))"
    }

    static func parseDate(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        if let secs = Double(s) { return Date(timeIntervalSince1970: secs > 1e11 ? secs / 1000 : secs) }
        return nil
    }

    static func dateShort(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return dash }
        guard let d = parseDate(s) else { return s }
        return d.formatted(date: .numeric, time: .omitted)
    }

    static func formatDateMs(_ ms: Int64?) -> String {
        guard let ms else { return dash }
        return Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .numeric, time: .omitted)
    }

    static func formatDateTimeTooltip(_ ms: Int64?) -> String? {
        guard let ms else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .standard)
    }

    static func formatTimeOnly(_ date: Date) -> String { date.formatted(date: .omitted, time: .standard) }

    static func relativeTime(_ s: String?, now: Date = Date()) -> String {
        guard let s, !s.isEmpty else { return dash }
        guard let d = parseDate(s) else { return s }
        let diff = Int(now.timeIntervalSince(d))
        if diff < 60 { return "just now" }
        if diff < 3600 { return "\(diff / 60)m ago" }
        if diff < 86400 { return "\(diff / 3600)h ago" }
        return "\(diff / 86400)d ago"
    }

    static func target(_ host: Host) -> String { "\(host.name) (\(host.address):\(host.port))" }
}
