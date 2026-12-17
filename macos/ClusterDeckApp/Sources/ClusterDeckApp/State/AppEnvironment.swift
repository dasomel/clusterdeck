import SwiftUI

private struct APIKey: EnvironmentKey { static let defaultValue = ClusterDeckAPI.live }

extension EnvironmentValues {
    /// The typed core API; replace with a `MockBackend`-backed one in previews/tests.
    var api: ClusterDeckAPI {
        get { self[APIKey.self] }
        set { self[APIKey.self] = newValue }
    }
}

/// Builds every shared store once; injected at the root via `.environment(...)`.
@MainActor
struct AppStores {
    let api: ClusterDeckAPI
    let profiles: ProfilesStore
    let inventory: InventoryStore
    let status: StatusStore
    let section: SectionStore
    let theme: ThemeStore
    let updates: UpdateStore

    init(api: ClusterDeckAPI = .live) {
        self.api = api
        profiles = ProfilesStore(api: api)
        inventory = InventoryStore(api: api)
        status = StatusStore()
        section = SectionStore()
        theme = ThemeStore()
        updates = UpdateStore(api: api)
    }
}

extension View {
    /// Injects all shared stores and the API.
    func clusterDeckEnvironment(_ s: AppStores) -> some View {
        self.environment(s.profiles)
            .environment(s.inventory)
            .environment(s.status)
            .environment(s.section)
            .environment(s.theme)
            .environment(s.updates)
            .environment(\.api, s.api)
            .preferredColorScheme(s.theme.preferredColorScheme)
    }
}
