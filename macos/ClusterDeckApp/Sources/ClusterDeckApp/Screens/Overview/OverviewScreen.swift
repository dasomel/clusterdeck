import SwiftUI

/// Port of src/screens/overview/OverviewScreen.tsx.
struct OverviewScreen: View {
    var isVisible: Bool
    var onOpenCluster: (String) -> Void
    var onConnectCluster: (String) -> Void
    var onNavigate: (AppSection) -> Void
    var onAddCluster: () -> Void

    @Environment(ProfilesStore.self) private var profiles
    @Environment(InventoryStore.self) private var inventory
    @Environment(StatusStore.self) private var status
    @Environment(SectionStore.self) private var section
    @Environment(ClusterSessionsStore.self) private var sessions
    @State private var model = OverviewModel()

    /// Reload key: statuses are (re)fetched when the screen becomes visible or the profile set changes.
    private struct LoadKey: Equatable { var visible: Bool; var ids: [String] }

    private var busy: Bool { model.loadingStatuses || inventory.loading }

    private func refresh() async {
        status.clearStatus()
        async let p: Void = profiles.reload()
        async let i: Void = inventory.refresh()
        async let s: Void = model.loadStatuses(profiles: profiles.profiles, sessions: sessions)
        _ = await (p, i, s)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader("Overview", meta: { Text("Cluster fleet and workstation status") }, actions: {
                Button { Task { await refresh() } } label: {
                    if busy { CDSpinner(size: 14) } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(CDIconButtonStyle(size: 30))
                .disabled(busy)
                .help("Refresh overview (⌘R)")
                .accessibilityLabel("Refresh overview")
            })
            ScrollView {
                VStack(spacing: CD.Space.s4) {
                    HStack(alignment: .top, spacing: CD.Space.s4) {
                        clustersCard.layoutPriority(1)
                        InfraGlance(inventory: inventory.inventory, loading: inventory.loading, error: inventory.error,
                                    onRetry: { Task { await inventory.refresh() } }, onOpen: { onNavigate(.infrastructure) })
                            .frame(minWidth: 260, idealWidth: 320, maxWidth: 360)
                    }
                    AttentionList(items: model.attention(profiles: profiles.profiles, inventory: inventory.inventory,
                                                         sessions: sessions),
                                  lastCheckedTime: OverviewModel.checkedText(model.lastChecked),
                                  onOpenCluster: onOpenCluster, onOpenInfrastructure: { onNavigate(.infrastructure) })
                }
                .padding(.horizontal, CD.Space.s6).padding(.vertical, CD.Space.s5)
            }
        }
        .task(id: LoadKey(visible: isVisible, ids: profiles.profiles.map(\.id))) {
            guard isVisible else { return }
            await model.loadStatuses(profiles: profiles.profiles, sessions: sessions)
        }
        .onChange(of: section.refreshToken(for: .overview)) { Task { await refresh() } }
    }

    private var clustersCard: some View {
        CDCard {
            VStack(alignment: .leading, spacing: CD.Space.s3) {
                HStack {
                    Label { Text("Clusters (\(profiles.profiles.count))").font(CD.Typo.title).foregroundStyle(CD.textPrimary) }
                        icon: { Image(systemName: "network").foregroundStyle(CD.accent) }
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { onAddCluster() } label: {
                        HStack(spacing: 4) { Image(systemName: "plus").font(.system(size: 10)); Text("Add") }
                    }
                    .buttonStyle(.cdSecondaryCompact)
                    .accessibilityLabel("Add cluster")
                }
                if profiles.profiles.isEmpty {
                    CDEmptyState(systemImage: "network", title: "No clusters yet", description: "Detect VMs running on this Mac, or add one by hand.") {
                        Button("Detect local VMs") { onNavigate(.infrastructure) }.buttonStyle(.cdPrimary)
                        Button("Add cluster manually") { onAddCluster() }.buttonStyle(.cdSecondary)
                    }
                } else {
                    VStack(spacing: CD.Space.s2) {
                        ForEach(profiles.profiles) { p in
                            FleetRow(profile: p, onOpen: onOpenCluster, onConnect: onConnectCluster)
                        }
                    }
                }
            }
        }
    }
}
