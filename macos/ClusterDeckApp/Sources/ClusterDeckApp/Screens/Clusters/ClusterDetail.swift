import SwiftUI

/// Port of ClusterDetail.tsx: header, workflow rail and the Nodes / Endpoints / Trust / Kubeconfig tabs.
struct ClusterDetail: View {
    var profile: Profile
    var onEdit: () -> Void
    var onDelete: () -> Void
    var onNavigateToKubeconfig: () -> Void
    var autoFocusConnect: Bool = false
    var isVisible: Bool = true

    @Environment(ProfilesStore.self) private var profiles
    @Environment(SectionStore.self) private var section
    @Environment(ClusterSessionsStore.self) private var sessions

    private var session: ClusterSession { sessions.session(for: profile) }

    private static let tabs: [CDTabBar.Tab] = [
        .init(id: "nodes", label: "Nodes"), .init(id: "endpoints", label: "Endpoints"),
        .init(id: "trust", label: "Trust"), .init(id: "kubeconfig", label: "Kubeconfig"),
    ]

    var body: some View {
        @Bindable var session = session
        VStack(alignment: .leading, spacing: CD.Space.s3) {
            ClusterHeader(
                profile: profile, busy: session.busy, connecting: session.connecting, testing: session.testing,
                needsSshPassword: profile.hosts.contains { $0.auth == .password },
                connectLocked: session.connectLocked,
                sshPassword: $session.sshPassword, bootstrapPassword: $session.bootstrapPassword,
                onConnect: { Task { await session.connect() } },
                onTest: { Task { await session.testConnection() } },
                onDiagnose: { Task { await session.openDoctor() } },
                onEdit: onEdit, onDelete: onDelete,
                focusConnect: isVisible && (autoFocusConnect || session.wantsPasswordFocus),
                onFocused: { section.focusConnectFor = nil; session.wantsPasswordFocus = false })

            // Motion is scoped to this container so header, tabs and tab content never animate with it.
            VStack(alignment: .leading, spacing: CD.Space.s3) {
                if let notice = session.status?.recreated ?? session.lastResult?.verification?.recreated {
                    RecreateNoticeBanner(profileId: profile.id, name: profile.name, notice: notice)
                        .id(profile.id)
                }

                PatchRail(steps: Rail.derive(profile: profile, lastResult: session.lastResult, status: session.status,
                                             activity: session.activity, progress: session.progress),
                          variant: .full)

                if let started = session.connectStartedAt {
                    ConnectProgressLine(profile: profile, started: started, current: session.progress.last)
                }

                if session.busy || !session.progress.isEmpty {
                    ActivityDrawer(events: session.progress, running: session.busy, open: $session.activityOpen)
                        .transition(.opacity)
                }
            }
            .cdMotion(session.busy || !session.progress.isEmpty)
            .cdMotion(session.status?.recreated ?? session.lastResult?.verification?.recreated)

            CDTabBar(tabs: Self.tabs, selection: $session.tab)

            ScrollView {
                tabContent
                    .padding(.vertical, CD.Space.s2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, CD.Space.s5).padding(.top, CD.Space.s4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            // ⌘↩ triggers Connect / Sync while this detail is the visible screen.
            if isVisible && !section.paletteOpen {
                Button("Connect / Sync") { if !session.busy { Task { await session.connect() } } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0).accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .sheet(isPresented: Binding(get: { session.conflictGroups != nil }, set: { if !$0 { session.closeConflictResolver() } })) {
            if let groups = session.conflictGroups {
                HostsConflictModal(groups: groups, currentProfileName: profile.name, profiles: profiles.profiles,
                                   busy: session.resolvingConflicts, error: session.resolveError,
                                   onConfirm: { Task { await session.resolveConflicts() } },
                                   onCancel: { session.closeConflictResolver() })
            }
        }
        .sheet(isPresented: Binding(get: { isVisible && session.doctorPresented },
                                    set: { if !$0 && isVisible { session.closeDoctor() } })) {
            DoctorSheet(session: session, profileName: profile.name)
        }
        .onDisappear { sessions.existing(profile.id)?.clearSecrets() }
        // Switching sections only hides the view, so onDisappear does not fire.
        .onChange(of: isVisible) { _, visible in if !visible { session.clearSecrets() } }
        .task(id: profile) {
            session.setProfile(profile)
            await session.load()
        }
        .onChange(of: section.refreshToken(for: .clusters)) { Task { await session.load() } }
        .onChange(of: profiles.trustVersion[profile.id] ?? 0, initial: true) { _, v in
            if v > 0 { Task { await session.refreshCaViews() } }
        }
    }

    @ViewBuilder private var tabContent: some View {
        switch session.tab {
        case "endpoints":
            EndpointsTab(
                profile: profile, isVisible: isVisible && session.tab == "endpoints",
                lastResult: session.lastResult, hostsStatus: session.hostsStatus,
                discoveringEndpoints: session.discoveringEndpoints, syncingHosts: session.syncingHosts,
                clearingHosts: session.clearingHosts,
                onScan: { Task { await session.discoverEndpoints() } },
                onSync: { Task { await session.syncHosts() } },
                onClear: { Task { await session.clearHosts() } },
                dnsConflicts: session.dnsConflicts, dnsSkipped: session.dnsSkipped, dnsStatus: session.dnsStatus,
                approvingZone: session.approvingZone,
                onApproveZone: { zone in Task { await session.approveZone(zone) } },
                onResolveConflicts: { session.openConflictResolver() },
                onOpenUrl: { url in Task { await session.openUrl(url) } })
        case "trust":
            TrustTab(caViews: session.caViews, scanning: session.discoveringEndpoints,
                     onScan: { Task { await session.discoverEndpoints() } }, caActionBusy: session.caActionBusy, caRemoveBusy: session.caRemoveBusy,
                     onTrust: { await session.trustCa($0) }, onRemove: { await session.removeCa($0) })
        case "kubeconfig":
            KubeconfigTab(profile: profile, merging: session.merging, onEdit: onEdit,
                          onMerge: { await session.mergeKubeconfig() }, onManage: onNavigateToKubeconfig)
        default:
            NodesTab(profile: profile, lastResult: session.lastResult, hostsStatus: session.hostsStatus,
                     onOpenSsh: { host in Task { await session.openSshSession(host) } })
        }
    }
}

/// Elapsed-time line for a running Connect: the latest progress message, else the whole chain.
struct ConnectProgressLine: View {
    var profile: Profile
    var started: Date
    var current: ProgressEvent?

    /// Only the core's name-resolution step (hosts file / local DNS) can raise the administrator prompt;
    /// it emits no events while the profile's mapping is off.
    static func adminPromptHint(profile: Profile, current: ProgressEvent?) -> String {
        guard profile.hostMapping != .off, current?.step == .dns, current?.state == .running else { return "" }
        return " macOS may ask for your administrator password."
    }

    private var chain: String {
        var steps = profile.bootstrap.enabled ? ["SSH bootstrap", "SSH"] : ["SSH"]
        if profile.kubeconfig != nil { steps += ["kubeconfig", "API verify"] }
        return steps.joined(separator: " → ")
    }

    var body: some View {
        TimelineView(.periodic(from: started, by: 1)) { context in
            HStack(spacing: CD.Space.s2) {
                CDSpinner(size: 12)
                Text("\(current?.message ?? "\(chain) in progress") (\(max(0, Int(context.date.timeIntervalSince(started))))s)"
                     + Self.adminPromptHint(profile: profile, current: current))
                    .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
