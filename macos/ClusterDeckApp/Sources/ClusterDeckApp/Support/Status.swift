import Foundation

/// Ports of src/lib/status.ts. `PillVariant` lives in Theme (shared with the Pill component).
struct StatusPillConfig: Sendable, Hashable {
    var variant: PillVariant
    var label: String
}

enum StatusPills {
    static func machineState(_ state: String) -> StatusPillConfig {
        let s = state.lowercased()
        if s == "running" { return .init(variant: .success, label: "running") }
        if s == "stale" { return .init(variant: .warning, label: "stale") }
        if ["stopped", "poweroff", "saved", "paused"].contains(s) { return .init(variant: .idle, label: state) }
        // Anything unrecognized: idle with raw string (never guess ok)
        return .init(variant: .idle, label: state.isEmpty ? "unknown" : state)
    }

    static func provider(_ status: String) -> StatusPillConfig {
        switch status.lowercased() {
        case "available": return .init(variant: .success, label: "available")
        case "demo": return .init(variant: .warning, label: "demo")
        case "error": return .init(variant: .danger, label: "error")
        case "not-installed": return .init(variant: .idle, label: "not installed")
        default: return .init(variant: .idle, label: status)
        }
    }

    static func k8s(_ kubernetes: String) -> StatusPillConfig {
        let k = kubernetes.trimmingCharacters(in: .whitespaces).lowercased()
        if k.isEmpty || ["unknown", "none", "no", "not detected"].contains(k) {
            return .init(variant: .idle, label: kubernetes.isEmpty ? "none" : kubernetes)
        }
        return .init(variant: .info, label: kubernetes)
    }
}
