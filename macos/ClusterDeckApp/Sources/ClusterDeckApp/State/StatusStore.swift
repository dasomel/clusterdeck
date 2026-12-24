import Foundation
import Observation

/// Port of src/components/StatusBanner.tsx's `StatusMessage` type.
struct StatusMessage: Sendable, Hashable, Identifiable {
    enum Kind: String, Sendable, Hashable { case success, warning, error }
    let id = UUID()
    var type: Kind
    var title: String
    var details: [String]?
    var time: String
    var nextActions: [NextAction] = []
    var profileId: String?
}

/// Port of src/state/StatusContext.tsx: the single banner shown by the status dock.
@MainActor @Observable
final class StatusStore {
    private(set) var statusMessage: StatusMessage?

    init() {}

    func pushStatus(_ type: StatusMessage.Kind, _ title: String, _ details: [String]? = nil,
                    nextActions: [NextAction] = [], profileId: String? = nil) {
        statusMessage = StatusMessage(type: type, title: title, details: details, time: Format.formatTimeOnly(Date()),
                                      nextActions: nextActions, profileId: profileId)
    }

    func pushStatus(_ content: StatusMessageContent) { pushStatus(content.type, content.title, content.details) }

    func setStatusMessage(_ message: StatusMessage?) { statusMessage = message }

    func clearStatus() { statusMessage = nil }
}
