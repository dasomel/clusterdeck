import SwiftUI

/// Port of screens/kubeconfig/ManagedTab.tsx.
struct ManagedTab: View {
    var managedConfigs: [ManagedProfileKubeconfig]

    @Environment(\.api) private var api
    @Environment(StatusStore.self) private var status
    @Environment(SectionStore.self) private var section

    var body: some View {
        CDTableContainer {
            CDTableHeader {
                HStack(spacing: CD.Space.s3) {
                    Text("Cluster Profile").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Server Endpoint").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Status / Size").frame(width: 110, alignment: .leading)
                    Text("Actions").frame(width: 50, alignment: .trailing)
                }
            }
            ForEach(managedConfigs) { mc in
                CDTableRow {
                    HStack(spacing: CD.Space.s3) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(mc.profileName).font(CD.Typo.ui(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                            Text(mc.profileId).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(mc.exists ? (mc.server ?? Format.dash) : "Not synced")
                            .font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        CDPill(mc.exists ? Format.formatBytes(mc.sizeBytes) : "Not synced", variant: mc.exists ? .ok : .idle)
                            .frame(width: 110, alignment: .leading)
                        Group {
                            if mc.exists {
                                CDIconButton(title: "Reveal \(mc.profileName) config in Finder", systemImage: "folder", size: 24) {
                                    Task { await KubeconfigActions.openInFinder(mc.path, api: api, status: status) }
                                }
                            }
                        }
                        .frame(width: 50, alignment: .trailing)
                    }
                }
            }
            if managedConfigs.isEmpty {
                CDEmptyState(systemImage: "doc.text", title: "No managed kubeconfigs",
                             description: "Add a kubeconfig source to a cluster to manage it here.", compact: true) {
                    Button("Go to Clusters") { section.setSection(.clusters) }.buttonStyle(.cdSecondaryCompact)
                }
            }
        }
        .accessibilityLabel("Managed Profile Kubeconfigs")
    }
}
