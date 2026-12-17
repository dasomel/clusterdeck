import SwiftUI

/// Port of NodesTab.tsx: cluster facts and the host list with SSH reachability.
struct NodesTab: View {
    var profile: Profile
    var lastResult: SessionResult?
    var hostsStatus: HostsFileStatus?
    var onOpenSsh: (String) -> Void

    private var verification: VerificationResult? { lastResult?.verification }

    private var hostsLabel: String {
        if hostsStatus?.isSynced == true { return "Synced" }
        return profile.hostMapping == .hosts ? "Auto-sync" : "Manual"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s4) {
            CDCollapsibleCard(id: "nodes.facts") {
                ClustersCardTitle(text: "Cluster facts")
            } content: {
                CDDefinitionList(items: [
                    .init("Context", text: profile.kubeconfig?.context ?? Format.dash, mono: true),
                    .init("API Endpoint", text: verification?.apiEndpoint ?? Format.dash, mono: true),
                    .init("Kubernetes Version", text: verification?.kubernetesVersion ?? Format.dash),
                    .init("/etc/hosts", text: hostsLabel),
                ])
            }

            CDCollapsibleCard(id: "nodes.hosts") {
                Text("Hosts (\(profile.hosts.count + (profile.bastion != nil ? 1 : 0)))")
                    .font(CD.Typo.ui(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
            } content: {
                VStack(spacing: 0) {
                    if let bastion = profile.bastion {
                        ClustersRow {
                            HStack(spacing: 6) {
                                Text(bastion.name).font(CD.Typo.mono(CD.Typo.sm, weight: .medium)).foregroundStyle(CD.textPrimary)
                                CDTag("Bastion")
                            }
                            Text("\(bastion.address):\(bastion.port)").font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                        } trailing: {
                            CDCopyButton(text: "\(bastion.address):\(bastion.port)", title: "Copy bastion address")
                            CDPill("Bastion Host", variant: .ok)
                        }
                    }
                    ForEach(profile.hosts, id: \.name) { host in
                        let result = lastResult?.hosts.first { $0.host == host.name }
                        let reachable = result?.reachable ?? false
                        let address = host.port != 22 ? "\(host.address):\(host.port)" : host.address
                        ClustersRow {
                            HStack(spacing: 6) {
                                Text(host.name).font(CD.Typo.mono(CD.Typo.sm, weight: .medium)).foregroundStyle(CD.textPrimary)
                                CDTag(host.auth == .password ? "password" : "key")
                            }
                            Text(address).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                            if let result, !reachable {
                                let detail = result.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !detail.isEmpty {
                                    Text(detail).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.danger).textSelection(.enabled)
                                }
                            }
                        } trailing: {
                            CDIconButton(title: "Open SSH session to \(host.name)", systemImage: "terminal", size: 26) { onOpenSsh(host.name) }
                            CDCopyButton(text: address, title: "Copy address of \(host.name)")
                            CDPill(reachable ? "SSH reachable" : "Needs retry", variant: reachable ? .ok : .warn)
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
            }
        }
    }
}
