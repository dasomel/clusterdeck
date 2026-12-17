import Foundation
import Observation

/// Port of src/state/InventoryContext.tsx.
@MainActor @Observable
final class InventoryStore {
    static let demoKey = "clusterdeck.inventoryDemo"

    private(set) var inventory: Inventory?
    private(set) var loading = false
    private(set) var error: String?
    private(set) var demo: Bool

    @ObservationIgnored private let api: ClusterDeckAPI
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var requestCounter = 0

    init(api: ClusterDeckAPI = .live, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        demo = defaults.bool(forKey: Self.demoKey)
    }

    func setDemo(_ value: Bool) async {
        demo = value
        defaults.set(value, forKey: Self.demoKey)
        await refresh()
    }

    func refresh() async {
        requestCounter += 1
        let id = requestCounter
        loading = true
        do {
            let data = try await api.discoverInventory(demo)
            // Drop out-of-order responses.
            if id == requestCounter { inventory = data; error = nil }
        } catch {
            // Keeps previous inventory data on failure.
            if id == requestCounter { self.error = (error as? APIError)?.message ?? String(describing: error) }
        }
        if id == requestCounter { loading = false }
    }

    func createFromEnvironment(_ environment: String) async throws -> EnvironmentProfileResult {
        try await api.createProfileFromEnvironment(environment)
    }
}
