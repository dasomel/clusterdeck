import SwiftUI

/// Port of ClusterHeader.tsx: title/meta, Test + Connect actions, edit/delete, password prompt.
struct ClusterHeader: View {
    var profile: Profile
    var busy: Bool
    var connecting: Bool
    var testing: Bool
    var needsSshPassword: Bool
    var connectLocked: Bool = false
    @Binding var sshPassword: String
    @Binding var bootstrapPassword: String
    var onConnect: () -> Void
    var onTest: () -> Void
    var onDiagnose: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void
    /// Replaces the React `connectButtonRef`: request keyboard focus on the Connect button.
    var focusConnect: Bool = false
    var onFocused: () -> Void = {}

    @FocusState private var connectFocused: Bool
    @State private var focusPassword = false

    private var needsPassword: Bool { needsSshPassword || profile.bootstrap.enabled }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack(alignment: .center, spacing: CD.Space.s3) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name).font(CD.Typo.screenTitle).foregroundStyle(CD.textPrimary)
                        .lineLimit(1).accessibilityAddTraits(.isHeader)
                    HStack(spacing: CD.Space.s2 - 2) {
                        Text(profile.id).font(CD.Typo.mono(CD.Typo.xs))
                        Text("·")
                        Text(Format.count(profile.hosts.count, "host"))
                        Text("·")
                        Text(profile.bastion != nil ? "Bastion" : "Direct")
                    }
                    .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                    .accessibilityElement(children: .combine)
                }
                Spacer(minLength: CD.Space.s3)

                Button(action: onDiagnose) { Label("Diagnose", systemImage: "stethoscope") }
                    .buttonStyle(.cdSecondaryCompact)
                    .disabled(busy)
                    .help("Check every hop and suggest fixes")

                Button(action: onTest) { CDBusyLabel(title: testing ? "Testing…" : "Test connection", systemImage: "terminal", busy: testing) }
                    .buttonStyle(.cdSecondaryCompact)
                    .disabled(busy)
                    .help("Probe host SSH reachability")

                Button(action: onConnect) { CDBusyLabel(title: connecting ? "Connecting…" : "Connect / Sync", systemImage: "terminal", busy: connecting) }
                    .buttonStyle(.cdPrimaryCompact)
                    .disabled(busy || connectLocked)
                    .focused($connectFocused)
                    .help("Bootstrap SSH, fetch kubeconfig, and sync endpoints (⌘↩)")

                CDIconButton(title: "Edit cluster", systemImage: "pencil", action: onEdit)
                CDIconButton(title: "Delete cluster", systemImage: "trash", danger: true, action: onDelete)
            }

            PasswordPrompt(needsSsh: needsSshPassword, needsBootstrap: profile.bootstrap.enabled,
                           sshPassword: $sshPassword, bootstrapPassword: $bootstrapPassword, focus: $focusPassword)
        }
        .onChange(of: focusConnect, initial: true) { _, wanted in
            guard wanted else { return }
            // Deferred: a freshly opened window cannot take focus during its first update.
            Task { @MainActor in
                if needsPassword { focusPassword = true } else { connectFocused = true }
                onFocused()
            }
        }
    }
}
