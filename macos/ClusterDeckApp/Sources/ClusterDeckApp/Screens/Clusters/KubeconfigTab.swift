import SwiftUI

/// Port of KubeconfigTab.tsx: profile kubeconfig source and merge into ~/.kube/config.
struct KubeconfigTab: View {
    var profile: Profile
    var merging: Bool
    var onEdit: () -> Void
    var onMerge: () async -> Void
    var onManage: () -> Void

    @Environment(\.api) private var api
    @State private var openingFinder = false

    var body: some View {
        if let kc = profile.kubeconfig {
            CDCollapsibleCard(id: "kubeconfig.source") {
                ClustersCardTitle(text: "Profile Kubeconfig Source")
            } content: {
                VStack(alignment: .leading, spacing: CD.Space.s4) {
                    CDDefinitionList(items: [
                        .init("Context Name", text: kc.context, mono: true),
                        .init("Control Plane Host", text: kc.controlPlane, mono: true),
                        .init("Remote Path", text: kc.remotePath, mono: true),
                        .init("Local Path") {
                            HStack(spacing: CD.Space.s2) {
                                Text(kc.localPath).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                                CDIconButton(title: "Reveal in Finder", systemImage: "folder", size: 22) { reveal(kc.localPath) }
                                    .disabled(openingFinder)
                            }
                        },
                    ])
                    Divider().overlay(CD.border)
                    HStack(alignment: .center, spacing: CD.Space.s3) {
                        Text("Merge this cluster's credentials and context into your workstation's ~/.kube/config.")
                            .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                        Spacer(minLength: CD.Space.s3)
                        Button { Task { await onMerge() } } label: {
                            CDBusyLabel(title: merging ? "Merging…" : "Merge to ~/.kube/config", systemImage: "doc.badge.plus", busy: merging)
                        }
                        .buttonStyle(.cdPrimaryCompact).disabled(merging)
                        .help("Add profile kubeconfig to ~/.kube/config (backs up first)")
                        Button(action: onManage) { CDBusyLabel(title: "Manage ~/.kube/config", systemImage: "arrow.up.right.square", busy: false) }
                            .buttonStyle(.cdSecondaryCompact)
                            .help("Open the Kubeconfig manager section")
                    }
                }
            }
        } else {
            CDEmptyState(systemImage: "doc.badge.gearshape", title: "No kubeconfig configured for this cluster",
                         description: "Add a kubeconfig source to fetch and merge Kubernetes credentials.") {
                Button("Edit cluster", action: onEdit).buttonStyle(.cdPrimary)
            }
        }
    }

    private func reveal(_ path: String) {
        openingFinder = true
        Task {
            try? await api.openPathInFinder(path)
            openingFinder = false
        }
    }
}
