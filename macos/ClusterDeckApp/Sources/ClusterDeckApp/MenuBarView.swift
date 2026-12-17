import AppKit
import Observation
import SwiftUI

/// Health summary shown as the status dot of a menu-bar cluster row.
enum MenuBarHealth: Sendable, Hashable {
    case unknown, healthy, warning, failing

    var variant: PillVariant {
        switch self {
        case .unknown: .idle
        case .healthy: .ok
        case .warning: .warn
        case .failing: .fail
        }
    }

    var label: String {
        switch self {
        case .unknown: "not verified"
        case .healthy: "healthy"
        case .warning: "needs attention"
        case .failing: "unreachable"
        }
    }

    /// Same semantics as `Attention.derive`: no hosts or an unverified Kubernetes API is a warning,
    /// unreachable SSH is a failure, and no persisted status is unknown.
    static func derive(profile: Profile, status: VerificationResult?) -> MenuBarHealth {
        if profile.hosts.isEmpty { return .warning }
        guard let status else { return .unknown }
        if !status.ssh { return .failing }
        if profile.kubeconfig != nil && !status.kubernetes { return .warning }
        return .healthy
    }
}

/// State for the menu-bar popover: persisted per-cluster statuses, loaded each time the popover opens.
@MainActor @Observable
final class MenuBarModel {
    private(set) var statuses: [String: VerificationResult] = [:]

    init() {}

    func load(profiles: [Profile], api: ClusterDeckAPI) async {
        var out: [String: VerificationResult] = [:]
        await withTaskGroup(of: (String, VerificationResult?).self) { group in
            for p in profiles { group.addTask { (p.id, (try? await api.getProfileStatus(p.id)) ?? nil) } }
            for await (id, s) in group { if let s { out[id] = s } }
        }
        statuses = out
    }

    func health(_ profile: Profile) -> MenuBarHealth { MenuBarHealth.derive(profile: profile, status: statuses[profile.id]) }
}

/// Menu-bar popover: per-cluster rows (status dot, name, Open / Connect) plus app-level actions.
struct MenuBarView: View {
    @Environment(ProfilesStore.self) private var profiles
    @Environment(SectionStore.self) private var section
    @Environment(UpdateStore.self) private var updates
    @Environment(\.api) private var api
    @Environment(\.openWindow) private var openWindow
    @State private var model = MenuBarModel()

    /// Brings the main window forward and routes like `MainWindow.openCluster`.
    private func open(_ id: String, connect: Bool) {
        profiles.select(id)
        section.focusConnectFor = connect ? id : nil
        section.setSection(.clusters)
        showMainWindow()
    }

    private func showMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            Text("Clusters").font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).foregroundStyle(CD.textTertiary)
                .textCase(.uppercase).accessibilityAddTraits(.isHeader)
            if profiles.profiles.isEmpty {
                Text(profiles.loading ? "Loading…" : "No clusters configured").font(CD.Typo.body).foregroundStyle(CD.textSecondary)
            } else {
                ForEach(profiles.profiles) { p in row(p) }
            }
            Divider()
            Button("Open ClusterDeck") { showMainWindow() }.buttonStyle(.cdSecondaryCompact)
            HStack {
                Button(updates.menuTitle) { Task { await updates.checkInteractively() } }
                    .buttonStyle(.plain).foregroundStyle(CD.textSecondary).disabled(updates.checking)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain).foregroundStyle(CD.textSecondary).keyboardShortcut("q")
            }
            .font(CD.Typo.caption)
        }
        .padding(CD.Space.s3)
        .frame(width: 300)
        .background(CD.bgElevated)
        .task { await model.load(profiles: profiles.profiles, api: api) }
    }

    private func row(_ p: Profile) -> some View {
        let health = model.health(p)
        return HStack(spacing: CD.Space.s2) {
            Circle().fill(health.variant.color).frame(width: 8, height: 8).accessibilityHidden(true)
            Button { open(p.id, connect: false) } label: {
                HStack {
                    Text(p.name).font(CD.Typo.body).foregroundStyle(CD.textPrimary).lineLimit(1)
                    Spacer(minLength: CD.Space.s2)
                    Text(Format.count(p.hosts.count, "host")).font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open cluster \(p.name), \(health.label)")
            Button("Connect") { open(p.id, connect: true) }
                .buttonStyle(.cdSecondaryCompact)
                .accessibilityLabel("Connect \(p.name)")
        }
    }
}
