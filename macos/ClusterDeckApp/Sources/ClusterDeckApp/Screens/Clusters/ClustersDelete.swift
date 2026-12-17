import Foundation

/// Banner copy for the outcome of deleting a profile (port of `handleDeleteConfirm` in ClustersScreen.tsx).
enum ClustersDelete {
    static func success(view: DnsApplyView?, profileName: String) -> StatusMessageContent {
        if let view, view.cancelled {
            return .init(type: .warning, title: "Profile Deleted (DNS Cleanup Incomplete)",
                         details: ["Admin approval was cancelled; local DNS resolver files could not be cleaned up."])
        }
        if let view, !view.conflicts.isEmpty {
            return .init(type: .warning, title: "Profile Deleted with DNS Conflicts",
                         details: ["Local DNS updated with conflicts: \(view.conflicts.map(\.zone).joined(separator: ", "))"])
        }
        return .init(type: .success, title: "Profile \"\(profileName)\" deleted", details: nil)
    }

    static func failure(message: String) -> StatusMessageContent {
        if message.contains("local DNS") {
            return .init(type: .warning, title: "Profile Deleted (DNS Cleanup Incomplete)", details: [message])
        }
        return .init(type: .error, title: "Failed to delete profile", details: [message])
    }
}
