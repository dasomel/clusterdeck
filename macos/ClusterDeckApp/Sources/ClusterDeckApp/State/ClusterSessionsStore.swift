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

    init(api: ClusterDeckAPI = .live, banner: StatusStore? = nil, profiles: ProfilesStore? = nil) {
        self.api = api
        self.banner = banner
        self.profiles = profiles
    }

    func session(for profile: Profile) -> ClusterSession {
        if let existing = sessions[profile.id] { return existing }
        let session = ClusterSession(api: api, banner: banner, profiles: profiles)
        session.setProfile(profile)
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
