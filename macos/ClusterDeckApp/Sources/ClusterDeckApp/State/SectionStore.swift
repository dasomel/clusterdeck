import Foundation
import Observation

/// The five top-level screens (port of `Section` in src/hooks/useSection.ts).
enum AppSection: String, CaseIterable, Sendable, Hashable, Identifiable {
    case overview, infrastructure, clusters, kubeconfig, settings

    var id: String { rawValue }

    var label: String {
        switch self {
        case .overview: "Overview"
        case .infrastructure: "Infrastructure"
        case .clusters: "Clusters"
        case .kubeconfig: "Kubeconfig"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .infrastructure: "server.rack"
        case .clusters: "network"
        case .kubeconfig: "doc.badge.gearshape"
        case .settings: "gearshape"
        }
    }

    var shortcutHint: String {
        switch self {
        case .overview: "⌘1"
        case .infrastructure: "⌘2"
        case .clusters: "⌘3"
        case .kubeconfig: "⌘4"
        case .settings: "⌘,"
        }
    }
}

/// Port of src/hooks/useSection.ts: current section, persisted, plus the set of visited sections (screens
/// are mounted lazily on first visit and kept alive afterwards).
@MainActor @Observable
final class SectionStore {
    static let storageKey = "clusterdeck.section"

    private(set) var section: AppSection
    private(set) var visited: Set<AppSection>
    /// Per-section counters bumped by ⌘R; each screen observes only its own, so hidden screens stay idle.
    private var refreshTokens: [AppSection: Int] = [:]
    /// Bumped by ⌘N; observed by ClustersScreen.
    private(set) var newClusterToken = 0
    @ObservationIgnored private var takenNewClusterToken = 0
    /// The ⌘K overlay of the main window.
    var paletteOpen = false
    /// One-shot request consumed by ClustersScreen: focus the Connect button of this profile.
    var focusConnectFor: String?

    @ObservationIgnored private let defaults: UserDefaults

    init(initial: AppSection = .clusters, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.storageKey).flatMap(AppSection.init(rawValue:)) ?? initial
        section = stored
        visited = [stored]
    }

    func setSection(_ next: AppSection) {
        section = next
        visited.insert(next)
        defaults.set(next.rawValue, forKey: Self.storageKey)
    }

    func refreshToken(for s: AppSection) -> Int { refreshTokens[s, default: 0] }

    func requestRefresh() { refreshTokens[section, default: 0] += 1 }

    func requestNewCluster() {
        guard section == .clusters else { return }
        newClusterToken += 1
    }

    /// True once per request, also for a ClustersScreen that mounts after the request was made.
    func takeNewClusterRequest() -> Bool {
        defer { takenNewClusterToken = newClusterToken }
        return newClusterToken > takenNewClusterToken
    }
}
