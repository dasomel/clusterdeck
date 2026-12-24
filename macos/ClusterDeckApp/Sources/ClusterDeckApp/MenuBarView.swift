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

/// Menu-bar popover: per-cluster rows (status dot, name, Open / Connect) plus app-level actions.
struct MenuBarView: View {
    @Environment(ProfilesStore.self) private var profiles
    @Environment(SectionStore.self) private var section
    @Environment(UpdateStore.self) private var updates
    @Environment(ClusterSessionsStore.self) private var sessions
    @Environment(\.openWindow) private var openWindow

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
                ScrollView {
                    VStack(spacing: CD.Space.s2) {
                        ForEach(profiles.profiles) { p in row(p) }
                    }
                }
                // Sized to its content up to the cap; a bare ScrollView collapses in a self-sizing popover.
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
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
        .task { await sessions.refreshStatuses(profiles.profiles) }
    }

    private func row(_ p: Profile) -> some View {
        let health = sessions.health(p)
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
            ConnectButton(profile: p, onNeedsWindow: { open(p.id, connect: true) })
        }
    }
}
