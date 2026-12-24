import SwiftUI

/// Port of screens/kubeconfig/KubeconfigScreen.tsx: header plus four tabs.
struct KubeconfigScreen: View {
    var isVisible: Bool

    @Environment(\.api) private var api
    @Environment(StatusStore.self) private var status
    @Environment(ProfilesStore.self) private var profilesStore
    @Environment(SectionStore.self) private var section
    @State private var model = KubeconfigModel()
    @State private var activeTab = "contexts"

    private func reload() async { await model.reload(api: api, status: status) }

    private var tabs: [CDTabBar.Tab] {
        [
            .init(id: "contexts", label: "Contexts (\(model.userConfig?.contexts.count ?? 0))"),
            .init(id: "backups", label: "Backups (\(model.backups.count))"),
            .init(id: "managed", label: "Managed (\(model.managedConfigs.count))"),
            .init(id: "trusted-cas", label: "Trusted CAs"),
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader("Kubeconfig") {
                Text(model.metaText).font(CD.Typo.monoBody)
            } actions: {
                if let cfg = model.userConfig, cfg.exists {
                    CDIconButton(title: "Reveal ~/.kube/config in Finder", systemImage: "folder") {
                        Task { await KubeconfigActions.openInFinder(cfg.path, api: api, status: status) }
                    }
                }
                CDIconButton(title: "Refresh kubeconfig details", systemImage: "arrow.clockwise") {
                    Task { await reload() }
                }
                .disabled(model.loading)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: CD.Space.s3) {
                    CDTabBar(tabs: tabs, selection: $activeTab)
                    switch activeTab {
                    case "backups":
                        BackupsTab(backups: model.backups, busy: model.loading, onReload: reload)
                    case "managed":
                        ManagedTab(managedConfigs: model.managedConfigs)
                    case "trusted-cas":
                        TrustedCasTab(profiles: model.profiles, onCaRemoved: { profilesStore.bumpTrust($0) }, onReload: reload)
                    default:
                        ContextsTab(userConfig: model.userConfig, busy: model.loading, onReload: reload)
                    }
                }
                .padding(.horizontal, CD.Space.s6).padding(.vertical, CD.Space.s5)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(CD.bg)
        // The screen stays mounted while hidden; refetch on show so ~/.kube/config details are not stale.
        .task(id: isVisible) { if isVisible { await reload() } }
        .onChange(of: section.refreshToken(for: .kubeconfig)) { Task { await reload() } }
    }
}
