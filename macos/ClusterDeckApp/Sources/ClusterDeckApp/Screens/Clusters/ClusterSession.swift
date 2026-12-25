// Port of src/hooks/useClusterSession.ts plus the cluster-scoped parts of src/hooks/useEndpoints.ts
// (hosts status, CA trust, DNS/hosts sync, conflict resolver) and the kubeconfig merge of ClusterDetail.tsx.
//
// Passwords (`sshPassword`, `bootstrapPassword`) live only in memory: they are passed as arguments to the
// core, cleared after every attempt, and never logged or persisted (AGENTS.md).
import AppKit
import Observation

/// Result of the last Connect / Sync in this session, shown inline next to the Connect buttons.
enum ConnectOutcome: Sendable, Hashable { case success, warning, failed }

@MainActor @Observable
final class ClusterSession {
    // MARK: session state
    var lastResult: SessionResult?
    var status: VerificationResult?
    var connecting = false
    var testing = false
    /// Doctor's kubeconfig fetch: it resets the core's progress log, so no Connect / Test may overlap it.
    var fetchingKubeconfig = false
    var merging = false
    var sshPassword = ""
    var bootstrapPassword = ""
    var connectStartedAt: Date?
    var connectOutcome: ConnectOutcome?
    /// Active detail tab, kept here so it survives switching clusters.
    var tab = "nodes"

    // MARK: progress (ADR-0017)
    var progress: [ProgressEvent] = []
    var activityOpen = false
    @ObservationIgnored var progressLog = ProgressLog()
    @ObservationIgnored var progressInterval: Duration = .milliseconds(300)

    // MARK: Connection Doctor
    var doctorPresented = false
    var doctorReport: DoctorReport?
    var doctorError: String?
    var diagnosing = false
    @ObservationIgnored var diagnoseGeneration = 0
    var fixing: DoctorAction?
    var pendingFix: PendingFix?
    /// One-shot request to focus the password prompt, consumed by the header.
    var wantsPasswordFocus = false

    // MARK: endpoints / hosts / DNS
    var hostsStatus: HostsFileStatus?
    var discoveringEndpoints = false
    var syncingHosts = false
    var clearingHosts = false
    var dnsConflicts: [DnsConflict] = []
    var dnsSkipped: [DnsSkippedHost] = []
    var dnsStatus: LocalDnsStatus?
    var approvingZone: String?
    var scanWarning: String?

    // MARK: CA trust
    var caViews: [DiscoveredCaView] = []
    var caActionBusy = false
    var caRemoveBusy = false

    // MARK: hosts conflict resolver
    var conflictGroups: ConflictGroups?
    var resolvingConflicts = false
    var resolveError: String?

    private(set) var profile: Profile?

    @ObservationIgnored let api: ClusterDeckAPI
    @ObservationIgnored private var banner: StatusStore?
    /// Seam for tests; opens System Settings.
    @ObservationIgnored var openSystemURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    @ObservationIgnored private var profilesStore: ProfilesStore?
    /// Only the latest status request is applied.
    @ObservationIgnored private var statusGeneration = 0
    /// `status` is a baseline against which a later, different persisted status counts as newer.
    @ObservationIgnored private var statusLoaded = false
    /// The profile was retargeted: the persisted status describes the old target until a new Connect.
    @ObservationIgnored private var awaitingReconnect = false

    init(api: ClusterDeckAPI = .live, banner: StatusStore? = nil, profiles: ProfilesStore? = nil) {
        self.api = api
        self.banner = banner
        self.profilesStore = profiles
    }

    // MARK: derived

    var busy: Bool { connecting || testing || fetchingKubeconfig }

    /// Set by the sessions store: true while "Connect all failing" runs.
    @ObservationIgnored var batchRunning: @MainActor () -> Bool = { false }
    /// Only the batch itself may connect while it runs.
    var connectLocked: Bool { batchRunning() }

    var activity: RailActivity { connecting ? .connecting : testing ? .testing : .idle }

    /// Drops typed passwords when the detail view goes away; the rest of the session is kept.
    func clearSecrets() {
        sshPassword = ""
        bootstrapPassword = ""
    }

    var needsSshPassword: Bool { profile?.hosts.contains { $0.auth == .password } ?? false }

    static func errorText(_ error: Error) -> String {
        (error as? APIError)?.userMessage ?? error.localizedDescription
    }

    private func push(_ type: StatusMessage.Kind, _ title: String, _ details: [String]? = nil,
                      actions: [NextAction] = []) {
        banner?.pushStatus(type, title, details, nextActions: actions, profileId: actions.isEmpty ? nil : profile?.id)
    }

    private func push(_ content: StatusMessageContent, actions: [NextAction] = []) {
        push(content.type, content.title, content.details, actions: actions)
    }

    /// What a probe or Connect measures against; a result is only valid while this is unchanged.
    struct Target: Equatable {
        var hosts: [Host]?
        var bastion: Bastion?
        var kubeconfig: KubeconfigSource?
    }

    var targetSnapshot: Target {
        Target(hosts: profile?.hosts, bastion: profile?.bastion, kubeconfig: profile?.kubeconfig)
    }

    private func pushDiscarded(_ name: String) {
        push(.warning, "\(name): result discarded", ["The profile changed while the operation was running. Run it again."])
    }

    // MARK: profile lifecycle

    /// Port of the `[profile?.id]` effects: a different id resets all ephemeral state; the same id only
    /// swaps in the edited profile, dropping evidence measured against a different connection target.
    func setProfile(_ new: Profile?) {
        let changed = new?.id != profile?.id
        let old = targetSnapshot
        profile = new
        guard changed else {
            if old != targetSnapshot {
                lastResult = nil
                connectOutcome = nil
                status = nil
                statusGeneration += 1
                statusLoaded = false
                awaitingReconnect = true
                progress = []
                doctorReport = nil
                pendingFix = nil
            }
            return
        }
        awaitingReconnect = false
        progress = []
        activityOpen = false
        doctorPresented = false
        doctorReport = nil
        doctorError = nil
        pendingFix = nil
        wantsPasswordFocus = false
        statusLoaded = false
        lastResult = nil
        status = nil
        sshPassword = ""
        bootstrapPassword = ""
        hostsStatus = nil
        caViews = []
        dnsConflicts = []
        dnsSkipped = []
        conflictGroups = nil
        resolveError = nil
        scanWarning = nil
        connectOutcome = nil
        connectStartedAt = nil
        tab = "nodes"
    }

    /// Initial loads for the selected profile (status, /etc/hosts state, DNS status).
    func load() async {
        await refreshStatus()
        await loadHostsStatus()
        if profile?.hostMapping == .localDns { await loadDnsStatus() } else { dnsStatus = nil }
    }

    /// A persisted status that changed since it was last read is newer than this session's probe and
    /// Connect evidence, so it supersedes them (scanned endpoints are kept).
    func refreshStatus() async {
        guard let profile else { status = nil; return }
        guard !awaitingReconnect else { status = nil; return }
        statusGeneration += 1
        let mine = statusGeneration
        let fetched: VerificationResult?
        do {
            fetched = try await api.getProfileStatus(profile.id)
        } catch {
            return // transient: keep the last status and baseline
        }
        guard mine == statusGeneration else { return }
        if statusLoaded, let fetched, fetched != status {
            lastResult?.verification = nil
            lastResult?.hosts = []
            connectOutcome = nil
        }
        status = fetched
        statusLoaded = true
    }

    /// Called when this session records its own evidence: the status persisted alongside it is not "newer".
    private func resetStatusBaseline() {
        statusGeneration += 1
        statusLoaded = false
    }

    func loadHostsStatus() async {
        guard let id = profile?.id else { hostsStatus = nil; return }
        do { hostsStatus = try await api.getHostsFileStatus(id) } catch { hostsStatus = nil }
    }

    func loadDnsStatus() async {
        do { dnsStatus = try await api.localDnsStatus() } catch { dnsStatus = nil }
    }

    /// Re-discovers CA views for the last known endpoints (trust changed elsewhere, e.g. Kubeconfig manager).
    func refreshCaViews() async {
        guard let profile else { return }
        do { caViews = try await api.discoverClusterCas(profile.id, lastResult?.endpoints ?? []) } catch { caViews = [] }
    }

    // MARK: connect / test

    func connect(fromBatch: Bool = false) async {
        guard let profile, !busy, fromBatch || !connectLocked else { return }
        connecting = true
        connectStartedAt = Date()
        connectOutcome = nil
        // Snapshot then clear right away so the secrets never outlive the attempt (also on early exit).
        let bootstrap = bootstrapPassword.isEmpty ? nil : bootstrapPassword
        let ssh = sshPassword.isEmpty ? nil : sshPassword
        defer {
            connecting = false
            connectStartedAt = nil
            bootstrapPassword = ""
            sshPassword = ""
        }
        let target = targetSnapshot
        do {
            let result = try await tracked(profile.id) { try await api.connectProfile(profile.id, bootstrap, ssh) }
            guard target == targetSnapshot else { pushDiscarded(profile.name); return }
            awaitingReconnect = false
            resetStatusBaseline()
            lastResult = SessionResult(result)
            await loadHostsStatus()
            if result.verification.kubernetes, !result.endpoints.isEmpty {
                do {
                    caViews = try await api.discoverClusterCas(profile.id, result.endpoints)
                } catch {
                    caViews = []
                }
            } else {
                caViews = []
            }
            guard target == targetSnapshot else { pushDiscarded(profile.name); return }
            let message = Messages.connect(result, profile)
            let failure = (message.details ?? []) + result.hosts.map(\.detail)
            push(message, actions: message.type == .success ? []
                 : NextAction.forFailure(failure, profile: profile, retry: .retryConnect))
            await refreshStatus()
            guard target == targetSnapshot else { return }
            let allUnreachable = !result.hosts.isEmpty && !result.hosts.contains { $0.reachable }
            connectOutcome = allUnreachable && !result.verification.kubernetes ? .failed
                : message.type == .success ? .success : .warning
        } catch {
            guard target == targetSnapshot else { pushDiscarded(profile.name); return }
            connectOutcome = .failed
            let text = Self.errorText(error)
            push(.error, "Connect & Sync error", [text],
                 actions: NextAction.forFailure([text], profile: profile, retry: .retryConnect))
        }
    }

    func testConnection() async {
        guard let profile, !busy else { return }
        testing = true
        let ssh = sshPassword.isEmpty ? nil : sshPassword
        defer {
            testing = false
            sshPassword = ""
        }
        let target = targetSnapshot
        do {
            let hosts = try await tracked(profile.id) { try await api.probeProfileHosts(profile.id, ssh) }
            guard target == targetSnapshot else { pushDiscarded(profile.name); return }
            resetStatusBaseline()
            // Probe-only: keep whatever verification an earlier Connect measured, else nil (rail uses persisted status).
            var next = lastResult ?? SessionResult()
            next.hosts = hosts
            lastResult = next
            connectOutcome = nil // the probe is newer evidence than the last Connect
            let message = Messages.test(hosts, profile)
            push(message, actions: message.type == .success ? []
                 : NextAction.forFailure(hosts.map(\.detail), profile: profile, retry: .retryTest))
        } catch {
            guard target == targetSnapshot else { pushDiscarded(profile.name); return }
            let text = Self.errorText(error)
            push(.error, "Test Connection error", [text],
                 actions: NextAction.forFailure([text], profile: profile, retry: .retryTest))
        }
    }

    // MARK: kubeconfig

    func mergeKubeconfig() async {
        guard let profile else { return }
        merging = true
        defer { merging = false }
        do {
            let res = try await api.mergeKubeconfigToSystem(profile.id, true)
            var details = [res.message]
            if let path = res.backup?.backupPath { details.append("Safety backup created: \(path)") }
            push(.success, "Added to ~/.kube/config", details)
            if let updated = try await api.getProfileStatus(profile.id) {
                resetStatusBaseline()
                if var prev = lastResult {
                    prev.verification = updated
                    lastResult = prev
                } else {
                    // Hosts were never probed: leave them unknown, not unreachable.
                    lastResult = SessionResult(verification: updated)
                }
            }
            await refreshStatus()
        } catch {
            push(.error, "Merge to ~/.kube/config failed", [Self.errorText(error)])
        }
    }

    // MARK: endpoints

    func discoverEndpoints() async {
        guard let profile else { return }
        discoveringEndpoints = true
        defer { discoveringEndpoints = false }
        do {
            let res = try await api.discoverClusterEndpoints(profile.id)
            let eps = res.endpoints
            scanWarning = res.warning
            var next = lastResult ?? SessionResult()
            next.endpoints = eps
            next.errors = res.warning.map { [$0] } ?? []
            lastResult = next
            do { caViews = try await api.discoverClusterCas(profile.id, eps) } catch { caViews = [] }
            if let warning = res.warning {
                push(.warning, "Endpoint Discovery Warning", [
                    "Found \(eps.count) external cluster endpoint(s), discovery or cache update was incomplete: \(warning)",
                ])
            } else {
                push(.success, "Endpoints Discovered", ["Found \(eps.count) external cluster endpoint(s) (APISIX, Ingress, Gateways)"])
            }
        } catch {
            scanWarning = nil
            push(.error, "Endpoint Discovery failed", [Self.errorText(error)])
        }
    }

    /// Returns what went wrong (or the warning), for callers whose own UI covers the banner.
    @discardableResult
    func syncHosts() async -> String? {
        guard let profile else { return nil }
        syncingHosts = true
        defer { syncingHosts = false }
        do {
            let res = try await api.syncHostsFile(profile.id)
            if var prev = lastResult { prev.endpoints = res.endpoints; lastResult = prev }
            await loadHostsStatus()
            dnsConflicts = res.dnsConflicts ?? []
            dnsSkipped = res.skippedHosts ?? []
            await loadDnsStatus()
            if profile.hostMapping == .localDns {
                let skipped = res.skippedHosts ?? []
                let outside = skipped.filter { $0.reasonKind == .outsideZones }.count
                let approved = Set(profile.approvedDnsZones.map { $0.lowercased() })
                var seen = Set<String>()
                let zones = skipped.flatMap(\.suggestedZones).filter { seen.insert($0).inserted && !approved.contains($0.lowercased()) }
                var details = [res.message]
                if outside > 0 && !zones.isEmpty {
                    details.append("\(outside) endpoint\(outside == 1 ? " is" : "s are") not served: approve \(zones.joined(separator: ", ")) to publish \(outside == 1 ? "it" : "them").")
                }
                let isWarning = !res.success || res.warning != nil
                push(isWarning ? .warning : .success, "Local DNS Synced", details)
            } else {
                push(.success, "Hosts File Synced", [res.message])
            }
            let groups = HostsConflicts.groupBlocking(res.conflicts, currentProfileId: profile.id)
            if HostsConflicts.hasBlocking(groups) { conflictGroups = groups }
            return res.success ? res.warning : res.message
        } catch {
            await loadDnsStatus()
            push(.error, "Sync Hosts failed", [Self.errorText(error)])
            return Self.errorText(error)
        }
    }

    func clearHosts() async {
        guard let profile else { return }
        clearingHosts = true
        defer { clearingHosts = false }
        do {
            let res = try await api.removeHostsFile(profile.id)
            await loadHostsStatus()
            if profile.hostMapping == .localDns {
                dnsConflicts = []
                dnsSkipped = []
                await loadDnsStatus()
                push(.success, "Removed from local DNS", [res.message])
            } else {
                push(.success, "Cleared from /etc/hosts", [res.message])
            }
        } catch {
            push(.error, profile.hostMapping == .localDns ? "Remove from local DNS failed" : "Clear /etc/hosts failed", [Self.errorText(error)])
        }
    }

    func approveZone(_ zone: String) async {
        guard let profile else { return }
        approvingZone = zone
        defer { approvingZone = nil }
        do {
            let view = try await api.approveDnsZone(profile.id, zone)
            dnsConflicts = view.conflicts
            dnsSkipped = view.skippedHosts
            await loadDnsStatus()
            await profilesStore?.reload()
            if view.cancelled {
                push(.warning, "Zone Approval Incomplete", ["Admin approval was cancelled. \(zone) was added to approved zones, but local DNS was not updated."])
            } else if !view.conflicts.isEmpty {
                push(.warning, "DNS Zone Approved with Conflicts", ["\(zone) was approved, but DNS conflicts need resolution: \(view.conflicts.map(\.zone).joined(separator: ", "))."])
            } else if let scanWarning {
                push(.warning, "DNS Zone Approved with Warning", ["\(zone) approved, but the last scan was incomplete (\(scanWarning)); press Scan or Sync."])
            } else if (view.zoneRecords?[zone] ?? 0) > 0 {
                push(.success, "DNS Zone Approved", ["\(zone) is now served by local DNS for \(profile.name)."])
            } else {
                push(.warning, "DNS Zone Approved", ["\(zone) approved, but no endpoints are cached yet; press Scan or Sync."])
            }
        } catch {
            push(.error, "Approve zone failed", [Self.errorText(error)])
        }
    }

    // MARK: conflict resolver

    func openConflictResolver() {
        guard let profile else { return }
        let groups = HostsConflicts.groupBlocking(hostsStatus?.conflicts ?? [], currentProfileId: profile.id)
        if HostsConflicts.hasBlocking(groups) { conflictGroups = groups }
    }

    func closeConflictResolver() {
        conflictGroups = nil
        resolveError = nil
    }

    /// Sequential on purpose: each removal shows its own admin prompt, and the first failure stops the rest.
    func resolveConflicts() async {
        guard let profile, let groups = conflictGroups else { return }
        resolveError = nil
        resolvingConflicts = true
        var removed: [String] = []
        do {
            for owner in groups.owners {
                let ownerId = owner.ownerId
                if ownerId == profile.id || !HostsConflicts.isSafeProfileId(ownerId) { continue }
                _ = try await api.removeHostsFile(ownerId)
                removed.append(ownerId)
                // Drop it right away so a retry after a later failure never re-removes it.
                conflictGroups?.owners.removeAll { $0.ownerId == ownerId }
            }
            conflictGroups = nil
            resolveError = nil
            push(.success, "Removed conflicting /etc/hosts blocks", [
                removed.isEmpty ? "Nothing to remove." : "Removed ClusterDeck blocks for: \(removed.joined(separator: ", "))",
            ])
        } catch {
            let text = Self.errorText(error)
            resolveError = text
            push(.error, "Remove conflicting block failed", (removed.isEmpty ? [] : ["Already removed: \(removed.joined(separator: ", "))"]) + [text])
        }
        await loadHostsStatus()
        resolvingConflicts = false
    }

    // MARK: CA trust

    func trustCa(_ target: DiscoveredCaView) async {
        guard let profile else { return }
        caActionBusy = true
        defer { caActionBusy = false }
        do {
            if target.status == .rotated {
                _ = try await api.replaceCa(profile.id, target.secretRef)
            } else {
                _ = try await api.trustCa(profile.id, target.secretRef)
            }
            let name = target.subjectCn.isEmpty ? target.secretRef : target.subjectCn
            push(.success, target.status == .rotated ? "CA Trust Updated" : "CA Trusted", [
                "\(name) is now trusted for \(target.sourceHosts.count) host(s). Safari/Chrome will stop warning on them.",
            ])
            await refreshCaViews()
        } catch {
            push(.error, "CA Trust failed", [Self.errorText(error)])
        }
    }

    func removeCa(_ target: DiscoveredCaView) async {
        guard let profile else { return }
        caRemoveBusy = true
        defer { caRemoveBusy = false }
        do {
            try await api.removeCa(profile.id, target.secretRef)
            let name = target.subjectCn.isEmpty ? target.secretRef : target.subjectCn
            push(.success, "CA Trust Removed", [
                "\(name) is no longer trusted locally. You can re-trust it later if the cluster is rebuilt with a new CA.",
            ])
            await refreshCaViews()
        } catch {
            push(.error, "CA Remove failed", [Self.errorText(error)])
        }
    }

    // MARK: open

    func openSshSession(_ hostName: String) async {
        guard let profile else { return }
        do {
            if let note = try await api.openSshSession(profile.id, hostName) { push(.warning, note) }
        } catch {
            push(.error, "Failed to open SSH session", [Self.errorText(error)])
        }
    }

    func openUrl(_ url: String) async {
        do {
            if let note = try await api.openUrlInBrowser(url) { push(.warning, note) }
        } catch {
            push(.error, "Failed to open browser", [Self.errorText(error)])
        }
    }
}
