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

    /// Same semantics as `Attention.derive` for the persisted status; this session's probe and Connect
    /// results are newer evidence and win.
    static func derive(profile: Profile, status: VerificationResult?, lastResult: SessionResult? = nil,
                       connectFailed: Bool = false) -> MenuBarHealth {
        if profile.hosts.isEmpty { return .warning }
        if connectFailed { return .failing }
        let probe = lastResult?.hosts ?? []
        let reachable = probe.filter(\.reachable).count
        if !probe.isEmpty && reachable == 0 { return .failing }
        guard let v = lastResult?.verification ?? status else { return reachable < probe.count ? .warning : .unknown }
        if probe.isEmpty && !v.ssh { return .failing }
        if reachable < probe.count { return .warning }
        if profile.kubeconfig != nil && !v.kubernetes { return .warning }
        return .healthy
    }

    /// Fleet aggregate. An unverified cluster outranks healthy ones so the icon never shows a false all-clear.
    static func worst(_ all: [MenuBarHealth]) -> MenuBarHealth {
        for level in [MenuBarHealth.failing, .warning, .unknown] where all.contains(level) { return level }
        return all.isEmpty ? .unknown : .healthy
    }

    var symbol: String {
        switch self {
        case .unknown: "shippingbox"
        case .healthy: "shippingbox.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failing: "xmark.octagon.fill"
        }
    }

    /// Menu-bar images are templates (monochrome) by default, so the colored states are rendered explicitly.
    var menuBarImage: NSImage {
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: "ClusterDeck: \(label)") ?? NSImage()
        guard self != .unknown else { return base }
        let color = NSColor(variant.color)
        let image = base.withSymbolConfiguration(.init(paletteColors: self == .healthy ? [color] : [.white, color])) ?? base
        image.isTemplate = false
        return image
    }
}

/// Status-item icon: the worst state across all clusters.
struct MenuBarLabel: View {
    var profiles: ProfilesStore
    var sessions: ClusterSessionsStore

    var body: some View {
        Image(nsImage: sessions.worstHealth(profiles.profiles).menuBarImage)
    }
}

/// Menu-bar cockpit: per-cluster health, live step and quick actions, plus app-level actions.
/// Service login is never reachable from here (ADR-0014).
struct MenuBarView: View {
    @Environment(ProfilesStore.self) private var profiles
    @Environment(SectionStore.self) private var section
    @Environment(UpdateStore.self) private var updates
    @Environment(StatusStore.self) private var status
    @Environment(ClusterSessionsStore.self) private var sessions
    @Environment(\.openWindow) private var openWindow

    private func showMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private var commands: ClusterCommands {
        ClusterCommands(surface: .menuBar, profiles: profiles, sections: section, sessions: sessions, status: status,
                        showWindow: showMainWindow)
    }

    var body: some View {
        let failing = sessions.failingDirect(profiles.profiles)
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack(spacing: CD.Space.s2) {
                Text("Clusters").font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).textCase(.uppercase)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(CockpitStatus.summary(profiles.profiles.map { sessions.health($0) })).font(CD.Typo.ui(CD.Typo.xs))
            }
            .foregroundStyle(CD.textTertiary)
            .padding(.horizontal, CD.Space.s2)
            if profiles.profiles.isEmpty {
                if profiles.loading {
                    CDBusyLabel(title: "Loading…", systemImage: nil, busy: true)
                        .font(CD.Typo.body).foregroundStyle(CD.textSecondary).padding(.horizontal, CD.Space.s2)
                } else {
                    CDEmptyState(systemImage: "shippingbox", title: "No clusters configured",
                                 description: "Add a cluster to connect from the menu bar.", compact: true) {
                        Button("Add cluster") { Task { await commands.perform(.newCluster) } }
                            .buttonStyle(.cdSecondaryCompact)
                    }
                }
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(profiles.profiles) { CockpitRow(profile: $0, commands: commands) }
                    }
                }
                // Sized to its content up to the cap; a bare ScrollView collapses in a self-sizing popover.
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: CD.Space.s2) {
                Button("Open ClusterDeck") { showMainWindow() }.buttonStyle(.cdSecondaryCompact)
                Spacer(minLength: 0)
                if sessions.connectingAll {
                    CDBusyLabel(title: sessions.cancellingAll ? "Cancelling…" : "Connecting…", systemImage: nil, busy: true)
                        .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                    Button("Cancel") { sessions.cancelConnectFailing() }
                        .buttonStyle(.cdSecondaryCompact)
                        .disabled(sessions.cancellingAll)
                        .help("Stop after the cluster that is connecting now")
                } else if !failing.isEmpty {
                    Button {
                        Task { await sessions.connectFailing(profiles.profiles) }
                    } label: {
                        Text("Connect all failing (\(failing.count))")
                    }
                    .buttonStyle(.cdPrimaryCompact)
                    .help("Key-auth clusters only; clusters that need a password are skipped")
                }
            }
            HStack(spacing: CD.Space.s3) {
                Button(updates.menuTitle) { Task { await updates.checkInteractively() } }
                    .disabled(updates.checking)
                Spacer()
                Button("Settings") { Task { await commands.perform(.goTo(.settings)) } }
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .buttonStyle(.plain).foregroundStyle(CD.textSecondary)
            .font(CD.Typo.caption)
        }
        .padding(CD.Space.s3)
        .frame(width: 320)
        .background(CD.bgElevated)
        .task { await sessions.refreshStatuses(profiles.profiles) }
    }
}
