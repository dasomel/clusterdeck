import SwiftUI

/// Port of TrustTab.tsx: discovered cluster CAs with trust / remove confirmations.
struct TrustTab: View {
    var caViews: [DiscoveredCaView]
    var scanning: Bool
    var onScan: () -> Void
    var caActionBusy: Bool
    var caRemoveBusy: Bool
    var onTrust: (DiscoveredCaView) async -> Void
    var onRemove: (DiscoveredCaView) async -> Void

    @State private var trustTarget: DiscoveredCaView?
    @State private var removeTarget: DiscoveredCaView?

    private func name(_ ca: DiscoveredCaView) -> String { ca.subjectCn.isEmpty ? ca.secretRef : ca.subjectCn }
    private func expires(_ ca: DiscoveredCaView) -> String { ca.notAfter.isEmpty ? "unknown" : ca.notAfter }

    var body: some View {
        CDCollapsibleCard(id: "trust.cas") {
            ClustersCardTitle(text: "Cluster Certificate Authorities (\(caViews.count))")
        } content: {
            if caViews.isEmpty {
                CDEmptyState(systemImage: "checkmark.shield", title: "No certificate authorities found",
                             description: "Scan the cluster's endpoints to discover its certificate authorities.") {
                    Button(action: onScan) { CDBusyLabel(title: scanning ? "Scanning…" : "Scan endpoints", systemImage: nil, busy: scanning) }
                        .buttonStyle(.cdSecondaryCompact).disabled(scanning)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(caViews) { ca in
                        ClustersRow {
                            HStack(spacing: CD.Space.s2) {
                                Text(name(ca)).font(CD.Typo.mono(CD.Typo.sm, weight: .medium)).foregroundStyle(CD.textPrimary)
                                switch ca.status {
                                case .trusted: CDPill("CA Trusted", variant: .ok)
                                case .rotated: CDPill("CA Changed", variant: .warn)
                                case .new: CDPill("CA Untrusted", variant: .warn)
                                }
                            }
                            Text("\(ca.sourceHosts.count) host(s) · expires \(expires(ca))")
                                .font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                            ForEach(Array(ca.warnings.enumerated()), id: \.offset) { _, warning in
                                Label(warning, systemImage: "exclamationmark.circle")
                                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.warning)
                            }
                        } trailing: {
                            if ca.status == .trusted {
                                Button("Remove") { removeTarget = ca }
                                    .buttonStyle(.cdDangerCompact)
                                    .accessibilityLabel("Remove trust for \(name(ca))")
                            } else {
                                Button(ca.status == .rotated ? "Update Trust" : "Trust CA") { trustTarget = ca }
                                    .buttonStyle(.cdSecondaryCompact)
                                    .accessibilityLabel("\(ca.status == .rotated ? "Update trust for" : "Trust") \(name(ca))")
                            }
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
            }
        }
        .sheet(item: $trustTarget) { target in
            ConfirmModal(
                title: target.status == .rotated ? "Update trust for \"\(name(target))\"?" : "Trust CA \"\(name(target))\"?",
                message: target.status == .rotated
                    ? "This cluster's CA has changed since it was last trusted (likely a clean reinstall). Remove the old trust entry and trust the new certificate (SHA-256 \(target.fingerprintSha256.prefix(16))..., expires \(expires(target))) for \(target.sourceHosts.count) host(s)? macOS will ask you to confirm in a system dialog."
                    : "Add this certificate (SHA-256 \(target.fingerprintSha256.prefix(16))..., expires \(expires(target))) to your login keychain so Safari/Chrome stop warning on \(target.sourceHosts.count) host(s) behind it? macOS will ask you to confirm in a system dialog.",
                confirmLabel: target.status == .rotated ? "Update Trust" : "Trust CA",
                isDanger: false,
                busy: caActionBusy,
                onConfirm: { Task { await onTrust(target); trustTarget = nil } },
                onCancel: { if !caActionBusy { trustTarget = nil } })
        }
        .sheet(item: $removeTarget) { target in
            ConfirmModal(
                title: "Remove local trust for \"\(name(target))\"?",
                message: "This removes the CA from your login keychain and stops ClusterDeck from tracking it as trusted for \(target.sourceHosts.count) host(s). Safari/Chrome will warn on these hosts again until you re-trust the CA. macOS will ask you to confirm in a system dialog.",
                confirmLabel: "Remove",
                isDanger: true,
                busy: caRemoveBusy,
                onConfirm: { Task { await onRemove(target); removeTarget = nil } },
                onCancel: { if !caRemoveBusy { removeTarget = nil } })
        }
    }
}
