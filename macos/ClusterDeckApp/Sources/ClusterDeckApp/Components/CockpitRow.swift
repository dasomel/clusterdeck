import SwiftUI

/// One cluster in the menu-bar cockpit. The quick actions share the status line and appear on hover or
/// keyboard focus, so the list never changes height under the pointer.
struct CockpitRow: View {
    var profile: Profile
    var commands: ClusterCommands

    @Environment(ClusterSessionsStore.self) private var sessions
    @State private var hovering = false
    @State private var copied = false
    @FocusState private var focused: QuickAction?

    private enum QuickAction: Hashable { case ssh, diagnose, copy }

    var body: some View {
        let session = sessions.session(for: profile)
        let health = sessions.health(profile)
        let can = ClusterAvailability(profile, busy: session.busy)
        let line = CockpitStatus.derive(
            connecting: session.connecting, testing: session.testing, step: session.progress.last?.message,
            outcome: session.connectOutcome, health: health, lastVerified: session.status?.lastVerified)
        let showActions = hovering || focused != nil || copied
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: CD.Space.s2) {
                Circle().fill(health.variant.color).frame(width: 8, height: 8).accessibilityHidden(true)
                Button { run(.openCluster(profile.id)) } label: {
                    Text(profile.name).font(CD.Typo.ui(CD.Typo.md, weight: .medium)).foregroundStyle(CD.textPrimary)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open \(profile.name) · \(Format.count(profile.hosts.count, "host"))")
                .accessibilityLabel("Open cluster \(profile.name), \(health.label)")
                // The quick actions are invisible, hence unreachable by VoiceOver, until hover or focus.
                .accessibilityActions {
                    ForEach(can.sshHosts, id: \.self) { host in
                        Button("Open SSH terminal on \(host)") { run(.openSsh(profile.id, host: host)) }
                    }
                    if can.canDiagnose {
                        Button("Diagnose") { run(.diagnose(profile.id)) }
                    }
                    if can.contextName != nil {
                        Button("Copy context name") { run(.copyContext(profile.id)) }
                        Button("Copy kubectl command") { copy() }
                    }
                    if can.canConnect && !session.connectLocked {
                        Button("Connect") { run(.connect(profile.id)) }
                    }
                }
                ConnectButton(profile: profile, onNeedsWindow: { run(.connect(profile.id)) })
            }
            HStack(spacing: CD.Space.s2) {
                Text(copied ? "Copied kubectl command" : line.text)
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(line.running ? CD.accent : CD.textTertiary)
                    .lineLimit(1).truncationMode(.tail).help(line.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: CD.Space.s1) {
                    if can.sshHosts.count > 1 {
                        Menu {
                            ForEach(can.sshHosts, id: \.self) { host in
                                Button(host) { run(.openSsh(profile.id, host: host)) }
                            }
                        } label: {
                            Image(systemName: "terminal")
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 22, height: 20)
                        .focused($focused, equals: .ssh)
                        .help("Open SSH terminal")
                        .accessibilityLabel("Open SSH terminal for \(profile.name)")
                    } else if let host = can.sshHosts.first {
                        icon("Open SSH terminal", "terminal", .ssh) { run(.openSsh(profile.id, host: host)) }
                    }
                    icon("Diagnose", "stethoscope", .diagnose) { run(.diagnose(profile.id)) }
                        .disabled(!can.canDiagnose)
                    if can.contextName != nil {
                        icon("Copy kubectl command", copied ? "checkmark" : "doc.on.doc", .copy) { copy() }
                    }
                }
                .opacity(showActions ? 1 : 0)
            }
            .frame(height: 20)
            .padding(.leading, CD.Space.s4)
        }
        .padding(.horizontal, CD.Space.s2).padding(.vertical, 6)
        .background(hovering ? CD.hoverRow : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            ForEach(can.sshHosts, id: \.self) { host in
                Button("Open SSH terminal on \(host)") { run(.openSsh(profile.id, host: host)) }
            }
            Button("Diagnose") { run(.diagnose(profile.id)) }.disabled(!can.canDiagnose)
            if can.contextName != nil {
                Button("Copy context name") { run(.copyContext(profile.id)) }
                Button("Copy kubectl command") { copy() }
            }
        }
    }

    private func icon(_ title: String, _ symbol: String, _ id: QuickAction, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(CDIconButtonStyle(size: 20))
            .focused($focused, equals: id)
            .help(title)
            .accessibilityLabel("\(title) for \(profile.name)")
    }

    private func run(_ action: PaletteAction) { Task { await commands.perform(action) } }

    private func copy() {
        run(.copyKubectl(profile.id))
        copied = true
        Task { try? await Task.sleep(for: .milliseconds(1500)); copied = false }
    }
}
