import SwiftUI

/// Port of components/HostsConflictModal.tsx (ADR-0004). Present as the content of `.sheet(...)`.
/// Cancel is the default/escape action; the destructive button never takes Enter, so a stray key press
/// cannot remove a block. Only owners already validated by `HostsConflicts.groupBlocking` are listed.
struct HostsConflictModal: View {
    var groups: ConflictGroups
    var currentProfileName: String
    var profiles: [Profile]
    var busy: Bool
    var error: String? = nil
    var onConfirm: () -> Void
    var onCancel: () -> Void

    private var canRemove: Bool { !groups.owners.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s3) {
            HStack(spacing: CD.Space.s2) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(CD.danger)
                Text("Resolve /etc/hosts conflicts").font(CD.Typo.title).foregroundStyle(CD.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                CDIconButton(title: "Cancel", systemImage: "xmark", size: 26) { if !busy { onCancel() } }
                    .disabled(busy)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: CD.Space.s3) {
                    if canRemove {
                        Text("These entries come first in /etc/hosts, so they answer instead of \(currentProfileName). Remove the ClusterDeck block of each profile below from /etc/hosts? The administrator password is requested once per profile block removed, and only that profile's ClusterDeck block is removed.")
                    }
                    if let error { CDInlineBanner(text: error, kind: .error).accessibilityAddTraits(.updatesFrequently) }

                    ForEach(groups.owners, id: \.ownerId) { o in
                        let owner = profiles.first { $0.id == o.ownerId }
                        VStack(alignment: .leading, spacing: 2) {
                            (Text(owner?.name ?? o.ownerId).fontWeight(.semibold).foregroundStyle(CD.textPrimary)
                                + Text(" (\(o.ownerId))").font(CD.Typo.monoBody))
                            hostList(o.hosts)
                            if let owner, owner.hostMapping == .hosts {
                                CDInlineBanner(
                                    text: "Auto-sync is on for this profile, so its next Connect/Sync will add the block back. Turn off auto-sync on \(owner.name) to keep it removed.",
                                    kind: .warning)
                                    .padding(.top, CD.Space.s2)
                            }
                        }
                    }

                    if !groups.unmanaged.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Unmanaged /etc/hosts lines").fontWeight(.semibold).foregroundStyle(CD.textPrimary)
                            hostList(groups.unmanaged)
                            Text("ClusterDeck never edits these. Edit /etc/hosts manually to remove them.")
                        }
                    }
                }
                .font(CD.Typo.body).foregroundStyle(CD.textSecondary).lineSpacing(CD.Typo.lineSpacing)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 360)

            HStack(spacing: CD.Space.s2) {
                Spacer()
                Button(canRemove ? "Cancel" : "Close", action: onCancel)
                    .buttonStyle(.cdSecondaryCompact)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                if canRemove {
                    Button(action: onConfirm) {
                        CDBusyLabel(title: groups.owners.count > 1 ? "Remove blocks" : "Remove block", systemImage: nil, busy: busy)
                    }
                    .buttonStyle(.cdDangerCompact)
                    .disabled(busy)
                }
            }
        }
        .padding(CD.Space.s5)
        .frame(width: 480)
        .background(CD.bgElevated)
        .interactiveDismissDisabled(busy)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Resolve /etc/hosts conflicts")
    }

    private func hostList(_ hosts: [ShadowedHost]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(hosts.enumerated()), id: \.offset) { _, h in
                (Text("• ") + Text(h.hostname).font(CD.Typo.monoBody) + Text(" → ") + Text(h.otherIp).font(CD.Typo.monoBody))
                    .textSelection(.enabled)
            }
        }
        .padding(.leading, CD.Space.s2)
    }
}
