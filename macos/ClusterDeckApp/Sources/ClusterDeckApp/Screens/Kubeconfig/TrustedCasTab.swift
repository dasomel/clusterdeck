import SwiftUI

/// Port of screens/kubeconfig/TrustedCasTab.tsx. Removal deletes the CA from the login keychain; the
/// core triggers the macOS authorization prompt, so the button stays busy until it returns.
struct TrustedCasTab: View {
    var profiles: [Profile]
    var onCaRemoved: (String) -> Void
    var onReload: () async -> Void

    @Environment(\.api) private var api
    @Environment(StatusStore.self) private var status
    @Environment(SectionStore.self) private var section
    @State private var caToRemove: TrustedCaEntry?
    @State private var busy = false

    private var entries: [TrustedCaEntry] { TrustedCaEntry.all(in: profiles) }

    var body: some View {
        CDTableContainer {
            CDTableHeader {
                HStack(spacing: CD.Space.s3) {
                    Text("Certificate CN / Reference").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Cluster Profile").frame(width: 130, alignment: .leading)
                    Text("Expires").frame(width: 100, alignment: .leading)
                    Text("Trusted Date").frame(width: 90, alignment: .leading)
                    Text("Actions").frame(width: 50, alignment: .trailing)
                }
            }
            ForEach(entries) { ca in
                CDTableRow {
                    HStack(spacing: CD.Space.s3) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ca.displayName).font(CD.Typo.mono(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textPrimary)
                                .lineLimit(1).truncationMode(.middle)
                            if !ca.subjectCn.isEmpty {
                                Text(ca.secretRef).font(CD.Typo.mono(10)).foregroundStyle(CD.textTertiary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(ca.profileName).font(CD.Typo.body).foregroundStyle(CD.textPrimary).lineLimit(1)
                            .frame(width: 130, alignment: .leading)
                        Text(ca.notAfter.isEmpty ? "unknown" : ca.notAfter).font(CD.Typo.body).foregroundStyle(CD.textSecondary)
                            .lineLimit(1).frame(width: 100, alignment: .leading)
                        Text(Format.dateShort(ca.trustedAt)).font(CD.Typo.body).foregroundStyle(CD.textSecondary)
                            .frame(width: 90, alignment: .leading)
                        CDIconButton(title: "Remove trust for \(ca.displayName)", systemImage: "trash", danger: true, size: 24) {
                            caToRemove = ca
                        }
                        .disabled(busy)
                        .frame(width: 50, alignment: .trailing)
                    }
                }
            }
            if entries.isEmpty {
                CDEmptyState(systemImage: "checkmark.shield", title: "No trusted certificate authorities",
                             description: "Trust a CA from a cluster’s Trust tab and it is listed here.", compact: true) {
                    Button("Go to Clusters") { section.setSection(.clusters) }.buttonStyle(.cdSecondaryCompact)
                }
            }
        }
        .accessibilityLabel("Trusted Certificate Authorities")
        .sheet(item: $caToRemove) { ca in
            ConfirmModal(
                title: "Remove local trust for \"\(ca.displayName)\"?",
                message: "This removes the CA from your login keychain for profile \"\(ca.profileName)\". Safari/Chrome will warn on its hosts again until you re-trust the CA.",
                confirmLabel: "Remove", isDanger: true, busy: busy,
                onConfirm: { Task { await remove(ca) } },
                onCancel: { if !busy { caToRemove = nil } })
        }
    }

    private func remove(_ ca: TrustedCaEntry) async {
        busy = true
        defer { busy = false }
        if await KubeconfigActions.removeCa(ca, api: api, status: status) {
            caToRemove = nil
            onCaRemoved(ca.profileId)
            await onReload()
        }
    }
}
