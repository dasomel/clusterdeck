import SwiftUI

/// Port of src/App.tsx `AppShell`: NavRail + lazily mounted, kept-alive screens.
struct MainWindow: View {
    @Environment(ProfilesStore.self) private var profiles
    @Environment(InventoryStore.self) private var inventory
    @Environment(StatusStore.self) private var status
    @Environment(SectionStore.self) private var sectionStore
    @Environment(ThemeStore.self) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.api) private var api
    @Environment(ClusterSessionsStore.self) private var sessions
    @State private var version = AppVersion.bundleVersion ?? "…"
    /// Seam for the screenshot renderer: under `swift test` the bundle version is the test runner's.
    var versionOverride: String?

    private var badges: [AppSection: Int] {
        Self.badges(OverviewModel().attention(profiles: profiles.profiles, inventory: inventory.inventory, sessions: sessions))
    }

    static func badges(_ items: [AttentionItem]) -> [AppSection: Int] {
        var out: [AppSection: Int] = [:]
        let infra = items.filter { $0.target == .infrastructure }.count
        let clusters = items.filter { $0.target == .clusters }.count
        if infra > 0 { out[.infrastructure] = infra }
        if clusters > 0 { out[.clusters] = clusters }
        return out
    }

    private func openCluster(_ id: String, connect: Bool) {
        profiles.select(id)
        sectionStore.focusConnectFor = connect ? id : nil
        sectionStore.setSection(.clusters)
    }

    private func screen<V: View>(_ s: AppSection, @ViewBuilder _ content: () -> V) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(sectionStore.section == s ? 1 : 0)
            .allowsHitTesting(sectionStore.section == s)
            .accessibilityHidden(sectionStore.section != s)
    }

    var body: some View {
        HStack(spacing: 0) {
            NavRail(
                section: sectionStore.section,
                onSelect: { s in sectionStore.focusConnectFor = nil; sectionStore.setSection(s) },
                badges: badges,
                effectiveScheme: theme.effective(system: scheme),
                onToggleTheme: { theme.toggle(system: scheme) },
                version: versionOverride ?? version
            )
            ZStack {
                if sectionStore.visited.contains(.overview) {
                    screen(.overview) {
                        OverviewScreen(
                            isVisible: sectionStore.section == .overview,
                            onOpenCluster: { openCluster($0, connect: false) },
                            onConnectCluster: { openCluster($0, connect: true) },
                            onNavigate: { sectionStore.setSection($0) },
                            onAddCluster: { sectionStore.setSection(.clusters) }
                        )
                    }
                }
                if sectionStore.visited.contains(.infrastructure) {
                    screen(.infrastructure) {
                        InfrastructureScreen(isVisible: sectionStore.section == .infrastructure,
                                             onClusterReady: { openCluster($0, connect: true) })
                    }
                }
                if sectionStore.visited.contains(.clusters) {
                    screen(.clusters) {
                        ClustersScreen(isVisible: sectionStore.section == .clusters,
                                       onNavigateToKubeconfig: { sectionStore.setSection(.kubeconfig) },
                                       focusConnectFor: sectionStore.focusConnectFor)
                    }
                }
                if sectionStore.visited.contains(.kubeconfig) {
                    screen(.kubeconfig) { KubeconfigScreen(isVisible: sectionStore.section == .kubeconfig) }
                }
                if sectionStore.visited.contains(.settings) {
                    screen(.settings) { SettingsScreen(isVisible: sectionStore.section == .settings) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(sectionStore.paletteOpen)
        .accessibilityHidden(sectionStore.paletteOpen)
        .overlay { if sectionStore.paletteOpen { CommandPalette() } }
        .background(CD.bg)
        .foregroundStyle(CD.textPrimary)
        .task { version = await AppVersion.current(api: api) }
        // Closing the window does not reliably disappear its views. Sheets and the menu-bar panel cannot become main.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.canBecomeMain == true {
                sessions.clearSecrets()
                sectionStore.paletteOpen = false
            }
        }
    }
}
