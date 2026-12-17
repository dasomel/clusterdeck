import Foundation
import Observation

/// View state for the Overview screen (port of the `useState`/`loadStatuses` block in
/// src/screens/overview/OverviewScreen.tsx).
@MainActor @Observable
final class OverviewModel {
    private(set) var statuses: [String: VerificationResult?] = [:]
    private(set) var loadingStatuses = false
    private(set) var lastChecked = Date()

    @ObservationIgnored private var generation = 0

    init() {}

    /// Fetches the persisted status of every profile in parallel. A failed lookup yields `nil` for that
    /// profile (never aborts the others). No-op without profiles. Out-of-order runs are dropped.
    func loadStatuses(profiles: [Profile], api: ClusterDeckAPI) async {
        guard !profiles.isEmpty else { return }
        generation += 1
        let mine = generation
        loadingStatuses = true
        var results: [String: VerificationResult?] = [:]
        await withTaskGroup(of: (String, VerificationResult?).self) { group in
            for p in profiles {
                group.addTask { (p.id, (try? await api.getProfileStatus(p.id)) ?? nil) }
            }
            for await (id, status) in group { results.updateValue(status, forKey: id) }
        }
        guard mine == generation else { return }
        statuses = results
        loadingStatuses = false
        lastChecked = Date()
    }

    func attention(profiles: [Profile], inventory: Inventory?) -> [AttentionItem] {
        Attention.derive(profiles: profiles, statuses: statuses, inventory: inventory)
    }

    /// Status for a profile, flattening the missing/`nil` distinction.
    func status(for id: String) -> VerificationResult? { statuses[id] ?? nil }
}
