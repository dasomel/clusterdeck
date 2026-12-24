import Foundation
import Observation

/// Where a one-click Connect goes.
enum ConnectRoute: Sendable, Hashable {
    /// Key auth, no bootstrap: run right where the button is.
    case direct
    /// A password must be typed: open the main window and focus the prompt.
    case mainWindow

    static func of(_ profile: Profile) -> ConnectRoute {
        profile.bootstrap.enabled || profile.hosts.contains { $0.auth == .password } ? .mainWindow : .direct
    }
}

/// One `ClusterSession` per profile id, shared by the menu bar, Overview and Clusters so that session
/// state survives switching clusters. Sessions are dropped only when their profile is gone.
/// Observation happens on the sessions themselves; the lookup table is deliberately not observed so a
/// session can be created lazily while a view body is being evaluated.
@MainActor @Observable
final class ClusterSessionsStore {
    @ObservationIgnored private var sessions: [String: ClusterSession] = [:]
    @ObservationIgnored private let api: ClusterDeckAPI
    @ObservationIgnored private let banner: StatusStore?
    @ObservationIgnored private let profiles: ProfilesStore?
    /// A "Connect all failing" run is in progress.
    private(set) var connectingAll = false
    /// Cancel was pressed: the run stops once the Connect in flight returns (the core cannot abort it).
    private(set) var cancellingAll = false

    init(api: ClusterDeckAPI = .live, banner: StatusStore? = nil, profiles: ProfilesStore? = nil) {
        self.api = api
        self.banner = banner
        self.profiles = profiles
    }

    func session(for profile: Profile) -> ClusterSession {
        if let existing = sessions[profile.id] { return existing }
        let session = ClusterSession(api: api, banner: banner, profiles: profiles)
        session.setProfile(profile)
        session.batchRunning = { [weak self] in self?.connectingAll ?? false }
        sessions[profile.id] = session
        return session
    }

    func existing(_ id: String) -> ClusterSession? { sessions[id] }

    func prune(keeping ids: Set<String>) { sessions = sessions.filter { ids.contains($0.key) } }

    func clearSecrets() { sessions.values.forEach { $0.clearSecrets() } }

    /// Re-reads the persisted status of every profile in parallel.
    func refreshStatuses(_ list: [Profile]) async {
        // `list` may be stale by now: only touch profiles that still exist, using their current value.
        let live = profiles?.profiles
        let targets = live.map { live in list.compactMap { old in live.first { $0.id == old.id } } } ?? list
        await withTaskGroup(of: Void.self) { group in
            for profile in targets {
                let session = session(for: profile)
                session.setProfile(profile)
                group.addTask { await session.refreshStatus() }
            }
        }
    }

    /// Direct Connect from a user click outside the detail view. Re-entry is ignored by the session.
    func connect(_ profile: Profile) async {
        guard ConnectRoute.of(profile) == .direct else { return }
        let session = session(for: profile)
        session.setProfile(profile)
        await session.connect()
    }

    /// Failing clusters that can connect without a typed password.
    func failingDirect(_ list: [Profile]) -> [Profile] {
        list.filter { ConnectRoute.of($0) == .direct && !session(for: $0).busy && health($0) == .failing }
    }

    /// One at a time, so that administrator prompts never stack. Each step re-reads the profile, which may
    /// have been edited or deleted meanwhile. Stops at the first failure (e.g. a cancelled admin prompt).
    func connectFailing(_ list: [Profile]) async {
        guard !connectingAll else { return }
        connectingAll = true
        defer {
            connectingAll = false
            cancellingAll = false
        }
        for id in failingDirect(list).map(\.id) {
            if cancellingAll { break }
            guard let profile = (profiles?.profiles ?? list).first(where: { $0.id == id }),
                  ConnectRoute.of(profile) == .direct else { continue }
            let session = session(for: profile)
            session.setProfile(profile)
            guard !session.busy, health(profile) == .failing else { continue }
            await session.connect(fromBatch: true)
            if session.connectOutcome == .failed
                || (session.connectOutcome == .warning && session.lastResult?.errors.isEmpty == false) { break }
        }
    }

    func cancelConnectFailing() {
        if connectingAll { cancellingAll = true }
    }

    /// Banner buttons the session would ignore right now.
    func isBlocked(_ action: NextAction, profileId: String?) -> Bool {
        if action == .retryConnect && connectingAll { return true }
        guard let id = profileId, let session = existing(id) else { return false }
        return switch action {
        case .diagnose: session.busy
        case .startVm: session.busy || session.fixing != nil
        default: false
        }
    }

    /// A banner button was pressed. Returns true when the user has to type a password first.
    func perform(_ action: NextAction, on profile: Profile) async -> Bool {
        let session = session(for: profile)
        session.setProfile(profile)
        switch action {
        case .retryConnect:
            if ConnectRoute.of(profile) == .mainWindow && session.sshPassword.isEmpty && session.bootstrapPassword.isEmpty {
                return true
            }
            await session.connect()
        case .retryTest:
            if session.needsSshPassword && session.sshPassword.isEmpty { return true }
            await session.testConnection()
        case .diagnose:
            await session.openDoctor()
        case .startVm:
            session.doctorPresented = true
            await session.requestFix(DoctorFix(action: DoctorAction.startVm.rawValue, label: "Start VM", confirm: true))
            await session.diagnose()
        case .bootstrap:
            return true
        }
        return false
    }

    func statuses(_ list: [Profile]) -> [String: VerificationResult] {
        var out: [String: VerificationResult] = [:]
        for profile in list { out[profile.id] = session(for: profile).status }
        return out
    }

    func health(_ profile: Profile) -> MenuBarHealth {
        let s = session(for: profile)
        return MenuBarHealth.derive(profile: profile, status: s.status, lastResult: s.lastResult,
                                    connectFailed: s.connectOutcome == .failed)
    }

    func worstHealth(_ list: [Profile]) -> MenuBarHealth { MenuBarHealth.worst(list.map(health)) }
}
