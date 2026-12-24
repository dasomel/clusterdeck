import SwiftUI

/// One-click Connect with inline progress and result, used by the menu bar and Overview.
struct ConnectButton: View {
    var profile: Profile
    var title: String = "Connect"
    var onNeedsWindow: () -> Void

    @Environment(ClusterSessionsStore.self) private var sessions

    var body: some View {
        let session = sessions.session(for: profile)
        let outcome = session.connectOutcome
        HStack(spacing: CD.Space.s1) {
            if let outcome { resultIcon(outcome) }
            Button {
                switch ConnectRoute.of(profile) {
                case .direct: Task { await sessions.connect(profile) }
                case .mainWindow: onNeedsWindow()
                }
            } label: {
                CDBusyLabel(title: session.connecting ? session.progress.last?.step.shortLabel ?? "Connecting…" : outcome == .failed ? "Retry" : title,
                            systemImage: nil, busy: session.connecting)
            }
            .buttonStyle(.cdSecondaryCompact)
            .disabled(session.busy || session.connectLocked)
            .help(session.connecting ? session.progress.last?.message ?? "Connecting" : "")
            .accessibilityLabel("\(outcome == .failed ? "Retry connecting" : "Connect") \(profile.name)")
            .accessibilityValue(session.connecting ? session.progress.last?.step.shortLabel ?? "Connecting…" : "")
        }
    }

    private func resultIcon(_ outcome: ConnectOutcome) -> some View {
        let (symbol, color, text): (String, Color, String) = switch outcome {
        case .success: ("checkmark.circle.fill", CD.success, "Connected")
        case .warning: ("exclamationmark.triangle.fill", CD.warning, "Connected with warnings; see the main window")
        case .failed: ("xmark.circle.fill", CD.danger, "Connect failed; see the main window")
        }
        return Image(systemName: symbol).foregroundStyle(color).help(text).accessibilityLabel(text)
    }
}
