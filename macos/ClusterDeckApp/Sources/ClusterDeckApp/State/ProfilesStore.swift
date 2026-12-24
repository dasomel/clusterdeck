import Foundation
import Observation

/// Port of src/state/ProfilesContext.tsx.
@MainActor @Observable
final class ProfilesStore {
    private(set) var profiles: [Profile] = []
    private(set) var invalidProfiles: [InvalidProfileView] = []
    private(set) var selectedId: String?
    private(set) var loadError: String?
    private(set) var loading = true
    private(set) var trustVersion: [String: Int] = [:]

    @ObservationIgnored private let api: ClusterDeckAPI
    /// Called after the profile set was reloaded or a profile removed.
    @ObservationIgnored var onProfilesChanged: (@MainActor ([Profile]) -> Void)?

    init(api: ClusterDeckAPI = .live) { self.api = api }

    var selected: Profile? {
        guard let selectedId else { return nil }
        return profiles.first { $0.id == selectedId }
    }

    func reload() async {
        loading = true
        defer { loading = false }
        do {
            async let loaded = api.listProfiles()
            async let invalids = api.listInvalidProfiles()
            let (p, i) = try await (loaded, invalids)
            profiles = p
            invalidProfiles = i
            if let current = selectedId, p.contains(where: { $0.id == current }) {
                // keep selection
            } else {
                selectedId = p.first?.id
            }
            loadError = nil
            onProfilesChanged?(p)
        } catch {
            loadError = (error as? APIError)?.message ?? String(describing: error)
        }
    }

    func select(_ id: String?) { selectedId = id }

    /// Optimistically drops the profile locally, then asks the core to delete it.
    func remove(_ profile: Profile) async throws -> DnsApplyView? {
        let remaining = profiles.filter { $0.id != profile.id }
        profiles = remaining
        if selectedId == profile.id { selectedId = remaining.first?.id }
        onProfilesChanged?(remaining)
        return try await api.deleteProfile(profile.id)
    }

    func removeInvalid(key: String, fingerprint: String) async throws {
        invalidProfiles.removeAll { $0.key == key }
        try await api.deleteInvalidProfile(key, fingerprint)
    }

    func bumpTrust(_ profileId: String) { trustVersion[profileId, default: 0] += 1 }
}
