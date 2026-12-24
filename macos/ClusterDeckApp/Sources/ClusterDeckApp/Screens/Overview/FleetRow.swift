import SwiftUI

/// Port of src/screens/overview/FleetRow.tsx.
struct FleetRow: View {
    var profile: Profile
    var onOpen: (String) -> Void
    var onConnect: (String) -> Void

    @Environment(ClusterSessionsStore.self) private var sessions
    @State private var hovering = false

    /// "3 hosts · bastion · v1.30.0".
    static func subtitle(profile: Profile, status: VerificationResult?) -> String {
        var parts = [Format.count(profile.hosts.count, "host"), profile.bastion != nil ? "bastion" : "direct"]
        if let v = status?.kubernetesVersion, !v.isEmpty { parts.append(v) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let session = sessions.session(for: profile)
        let status = session.status
        return HStack(spacing: CD.Space.s3) {
            Button { onOpen(profile.id) } label: {
                VStack(alignment: .leading, spacing: CD.Space.s1) {
                    Text(profile.name).font(CD.Typo.ui(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                    Text(Self.subtitle(profile: profile, status: status))
                        .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                }
                .frame(minWidth: 160, alignment: .leading)
            }
            .buttonStyle(CDRowButtonStyle())
            .accessibilityLabel("Open cluster \(profile.name)")
            .accessibilityHint(Self.subtitle(profile: profile, status: status))

            HStack { Spacer(minLength: 0); PatchRail(steps: Rail.derive(profile: profile, lastResult: session.lastResult, status: status, activity: session.activity, progress: session.progress), variant: .mini); Spacer(minLength: 0) }

            ConnectButton(profile: profile, title: "Connect / Sync", onNeedsWindow: { onConnect(profile.id) })
        }
        .padding(.horizontal, CD.Space.s4).padding(.vertical, CD.Space.s3)
        .background(hovering ? CD.hoverRow : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
        .onHover { hovering = $0 }
        .cdMotion(hovering)
        .accessibilityElement(children: .contain)
    }
}
