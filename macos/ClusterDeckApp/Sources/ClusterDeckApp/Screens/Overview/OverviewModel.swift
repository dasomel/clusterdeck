import Foundation
import Observation

/// View state for the Overview screen (port of the `useState`/`loadStatuses` block in
/// src/screens/overview/OverviewScreen.tsx).
@MainActor @Observable
final class OverviewModel {
    private(set) var loadingStatuses = false
    private(set) var lastChecked = Date()
    /// Seam for the screenshot renderer, so the "Checked" time is reproducible on any machine and locale.
    static var checkedText: (Date) -> String = { Format.formatTimeOnly($0) }

    @ObservationIgnored private var generation = 0

    init() {}

    /// Refreshes every profile's status in the shared sessions, the single source of status.
    /// No-op without profiles. Only the latest run ends the loading state.
    func loadStatuses(profiles: [Profile], sessions: ClusterSessionsStore) async {
        guard !profiles.isEmpty else { return }
        generation += 1
        let mine = generation
        loadingStatuses = true
        await sessions.refreshStatuses(profiles)
        guard mine == generation else { return }
        loadingStatuses = false
        lastChecked = Date()
    }

    func attention(profiles: [Profile], inventory: Inventory?, sessions: ClusterSessionsStore) -> [AttentionItem] {
        var lastResults: [String: SessionResult] = [:]
        var failed: Set<String> = []
        for p in profiles {
            let session = sessions.session(for: p)
            lastResults[p.id] = session.lastResult
            if session.connectOutcome == .failed { failed.insert(p.id) }
        }
        return Attention.derive(profiles: profiles, statuses: sessions.statuses(profiles), inventory: inventory,
                                lastResults: lastResults, failedConnects: failed)
    }
}
