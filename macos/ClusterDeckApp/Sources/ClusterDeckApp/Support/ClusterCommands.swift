import AppKit

/// Runs palette and cockpit actions on top of the existing stores and session methods; every call comes
/// from a user gesture. No core command is added here.
@MainActor
struct ClusterCommands {
    enum Surface { case palette, menuBar }

    var surface: Surface
    var profiles: ProfilesStore
    var sections: SectionStore
    var sessions: ClusterSessionsStore
    var status: StatusStore
    /// Opens and activates the main window.
    var showWindow: @MainActor () -> Void = {}
    var copy: @MainActor (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }

    func perform(_ action: PaletteAction) async {
        // The palette disables the window behind it, including any sheet an action opens there.
        sections.paletteOpen = false
        switch action {
        case .goTo(let section):
            sections.focusConnectFor = nil
            sections.setSection(section)
            showWindow()
        case .openCluster(let id):
            reveal(id)
        case .newCluster:
            sections.setSection(.clusters)
            showWindow()
            sections.requestNewCluster()
        case .refresh:
            status.clearStatus()
            sections.requestRefresh()
        case .connect(let id):
            guard let profile = profile(id), !sessions.connectingAll else { return }
            if ConnectRoute.of(profile) == .mainWindow {
                reveal(id, focusPassword: true)
            } else {
                if surface == .palette { reveal(id) }
                await sessions.connect(profile)
            }
        case .test(let id):
            guard let profile = profile(id) else { return }
            let session = sessions.session(for: profile)
            session.setProfile(profile)
            if session.needsSshPassword && session.sshPassword.isEmpty {
                reveal(id, focusPassword: true)
            } else {
                reveal(id)
                await session.testConnection()
            }
        case .diagnose(let id):
            guard let profile = profile(id) else { return }
            reveal(id)
            await sessions.session(for: profile).openDoctor()
        case .openSsh(let id, let host):
            guard let profile = profile(id) else { return }
            let before = status.statusMessage?.id
            await sessions.session(for: profile).openSshSession(host)
            // A failure is only shown in the window's banner, so bring it forward.
            if surface == .menuBar && status.statusMessage?.id != before { reveal(id) }
        case .openUrl(let id, let url):
            guard let profile = profile(id) else { return }
            await sessions.session(for: profile).openUrl(url)
        case .copyContext(let id):
            copyContext(id, command: false)
        case .copyKubectl(let id):
            copyContext(id, command: true)
        }
    }

    private func profile(_ id: String) -> Profile? { profiles.profiles.first { $0.id == id } }

    private func reveal(_ id: String, focusPassword: Bool = false) {
        profiles.select(id)
        sections.focusConnectFor = focusPassword ? id : nil
        sections.setSection(.clusters)
        showWindow()
    }

    private func copyContext(_ id: String, command: Bool) {
        guard let profile = profile(id), let context = ClusterAvailability(profile, busy: false).contextName else { return }
        let text = command ? ClusterAvailability.kubectlCommand(context) : context
        copy(text)
        if surface == .palette { status.pushStatus(.success, "Copied to clipboard", [text]) }
    }
}
