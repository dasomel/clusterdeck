import Foundation

/// Recovery buttons offered on a Connect / Test failure banner.
enum NextAction: Sendable, Hashable {
    case retryConnect, retryTest, diagnose, startVm, bootstrap

    var label: String {
        switch self {
        case .retryConnect, .retryTest: "Retry"
        case .diagnose: "Diagnose"
        case .startVm: "Start VM"
        case .bootstrap: "Bootstrap"
        }
    }

    /// Deliberately conservative: Retry and Diagnose always; the others only on an explicit hint in the
    /// error text and only when this profile can actually run them.
    static func forFailure(_ texts: [String], profile: Profile, retry: NextAction) -> [NextAction] {
        let text = texts.joined(separator: "\n").lowercased()
        func mentions(_ needles: [String]) -> Bool { needles.contains { text.contains($0) } }
        var actions: [NextAction] = [retry, .diagnose]
        if DoctorAction.startVm.blocker(for: profile) == nil,
           mentions(["not running", "colima start", "limactl start"]) {
            actions.append(.startVm)
        }
        if profile.bootstrap.enabled, mentions(["permission denied", "authentication failed", "publickey"]) {
            actions.append(.bootstrap)
        }
        return actions
    }
}
