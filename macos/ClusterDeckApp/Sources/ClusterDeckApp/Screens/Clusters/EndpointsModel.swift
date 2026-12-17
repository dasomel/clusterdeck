import Foundation
import Observation

/// Port of src/hooks/useEndpoints.ts plus `useEndpointLogins` (EndpointLoginControls.tsx).
///
/// Service login (ADR-0014): credentials are fetched only from `reveal(_:)` (an explicit click), live
/// only in `revealed` (memory), are cleared after `revealTTL`, on profile/visibility/endpoint change,
/// when the discovered-endpoints card collapses, and on `onDisappear`. Nothing is logged or persisted.
@MainActor @Observable
final class EndpointsModel {
    static let revealTTL: Duration = .seconds(60)
    static let clipboardClearDelay: Duration = .seconds(60)
    static let copiedFlash: Duration = .milliseconds(1200)

    /// Everything the login state depends on; a change clears revealed credentials and reloads options.
    struct Inputs: Hashable, Sendable {
        struct EndpointKey: Hashable, Sendable {
            var id: String; var backendService: String?; var backendUpstream: String?; var ssoOidc: Bool?
        }
        var profileId: String
        var isVisible: Bool
        var endpoints: [EndpointKey]

        init(profileId: String, isVisible: Bool, endpoints: [DiscoveredEndpoint]) {
            self.profileId = profileId
            self.isVisible = isVisible
            self.endpoints = endpoints.map {
                EndpointKey(id: $0.resolvedId, backendService: $0.backendService, backendUpstream: $0.backendUpstream, ssoOidc: $0.ssoOidc)
            }
        }
    }

    struct LoginError: Hashable, Sendable { var endpointId: String; var message: String }

    // MARK: scan / sync state (useEndpoints)

    var lastResult: SessionResult?
    var endpoints: [DiscoveredEndpoint] {
        get { lastResult?.endpoints ?? [] }
        set {
            if lastResult == nil { lastResult = SessionResult(endpoints: newValue) } else { lastResult?.endpoints = newValue }
        }
    }
    var hostsStatus: HostsFileStatus?
    var dnsConflicts: [DnsConflict] = []
    var dnsSkipped: [DnsSkippedHost] = []
    var dnsStatus: LocalDnsStatus?
    var caViews: [DiscoveredCaView] = []
    var suggestedZones: SuggestedDnsZones?
    var discoveringEndpoints = false
    var syncingHosts = false
    var clearingHosts = false
    var approvingZone: String?
    var scanWarning: String?
    var conflictGroups: ConflictGroups?
    var resolvingConflicts = false
    var resolveError: String?

    // MARK: service-login state (useEndpointLogins)

    private(set) var optionsById: [String: EndpointLoginOption] = [:]
    private(set) var permissionsById: [String: PermissionState] = [:]
    private(set) var loadingEndpointId: String?
    /// Revealed credentials. In memory only; never persisted or logged (ADR-0014).
    private(set) var revealed: RevealedEndpointLogin?
    /// Keys are `<group>:<account>` so each account's password is masked independently.
    private(set) var visibleKeys: Set<String> = []
    private(set) var copiedKey: String?
    private(set) var clipboardNote: String?
    private(set) var errorByEndpoint: LoginError?

    // MARK: collaborators

    @ObservationIgnored var api: ClusterDeckAPI
    @ObservationIgnored var sleeper: EndpointsSleeper
    @ObservationIgnored var writePasteboard: @MainActor (String) -> Bool
    @ObservationIgnored var pushStatus: @MainActor (StatusMessage.Kind, String, [String]?) -> Void
    @ObservationIgnored var reloadProfiles: @MainActor () async -> Void

    @ObservationIgnored private var inputs: Inputs?
    @ObservationIgnored private var requestGen = 0
    @ObservationIgnored private var optionsGen = 0
    @ObservationIgnored private var cardCollapsed = false
    @ObservationIgnored private var revealTimer: Task<Void, Never>?
    @ObservationIgnored private var copiedTimer: Task<Void, Never>?
    @ObservationIgnored private(set) var optionsTask: Task<Void, Never>?
    @ObservationIgnored var suggestGen = 0

    init(api: ClusterDeckAPI = .live,
         sleeper: @escaping EndpointsSleeper = EndpointsLive.sleeper,
         writePasteboard: @escaping @MainActor (String) -> Bool = { EndpointsLive.writePasteboard($0) },
         pushStatus: @escaping @MainActor (StatusMessage.Kind, String, [String]?) -> Void = { _, _, _ in },
         reloadProfiles: @escaping @MainActor () async -> Void = {}) {
        self.api = api
        self.sleeper = sleeper
        self.writePasteboard = writePasteboard
        self.pushStatus = pushStatus
        self.reloadProfiles = reloadProfiles
    }

    /// Routes banner messages and the profile reload to the app stores.
    func bind(status: StatusStore, profiles: ProfilesStore) {
        pushStatus = { [weak status] type, title, details in status?.pushStatus(type, title, details) }
        reloadProfiles = { [weak profiles] in await profiles?.reload() }
    }

    // MARK: inputs

    /// Called whenever profile, tab visibility or the endpoint list changes (and on first appear).
    func update(_ new: Inputs) {
        let old = inputs
        inputs = new
        if old != new { clearRevealedState() }
        guard old != new else { return }
        optionsGen += 1
        optionsTask?.cancel()
        optionsTask = nil
        optionsById = [:]
        permissionsById = [:]
        guard new.isVisible, !new.endpoints.isEmpty else { return }
        let gen = optionsGen, profileId = new.profileId
        optionsTask = Task { await self.loadOptions(gen: gen, profileId: profileId) }
    }

    /// The view disappeared: drop credentials and invalidate every in-flight request.
    func teardown() {
        clearRevealedState()
        optionsGen += 1
        optionsTask?.cancel()
        optionsTask = nil
        inputs = nil
        copiedTimer?.cancel()
    }

    private func isCurrent(gen: Int, profileId: String) -> Bool {
        gen == optionsGen && inputs?.profileId == profileId && inputs?.isVisible == true
    }

    private var secretsKey: [[String]] {
        optionsById.keys.sorted().map { id in
            let o = optionsById[id]!
            return [o.endpointId, o.namespace, o.serviceName, o.secretName]
        }
    }

    private func setOptions(_ map: [String: EndpointLoginOption]) {
        let before = secretsKey
        optionsById = map
        if secretsKey != before { clearRevealedState() }
    }

    /// Loads login-capable endpoints and pre-checks RBAC (`kubectl auth can-i`) for each.
    func loadOptions(gen: Int, profileId: String) async {
        let opts: [EndpointLoginOption]
        do { opts = try await api.endpointLoginOptions(profileId) } catch {
            if gen == optionsGen { setOptions([:]); permissionsById = [:] }
            return
        }
        guard isCurrent(gen: gen, profileId: profileId) else { return }
        var map: [String: EndpointLoginOption] = [:]
        var perms: [String: PermissionState] = [:]
        for o in opts { map[o.endpointId] = o; perms[o.endpointId] = .checking }
        setOptions(map)
        permissionsById = perms

        let api = self.api
        await withTaskGroup(of: (String, Result<EndpointLoginOption, APIError>).self) { group in
            for o in opts {
                group.addTask {
                    do { return (o.endpointId, .success(try await api.checkEndpointLogin(profileId, o.endpointId))) } catch {
                        return (o.endpointId, .failure(APIError(message: error.endpointsRawMessage)))
                    }
                }
            }
            for await (id, result) in group {
                guard isCurrent(gen: gen, profileId: profileId) else { continue }
                switch result {
                case .success(let checked):
                    // The backend resolves the real Secret from the workload; show that name.
                    var next = optionsById
                    next[id] = checked
                    setOptions(next)
                    permissionsById[id] = .permitted
                case .failure(let err):
                    permissionsById[id] = err.message == "forbidden" ? .forbidden : .unknown
                }
            }
        }
    }

    // MARK: reveal / hide

    func handleCardToggle(open: Bool) {
        cardCollapsed = !open
        if !open { clearRevealedState() }
    }

    func clearRevealedState() {
        requestGen += 1
        revealTimer?.cancel()
        revealTimer = nil
        loadingEndpointId = nil
        revealed = nil
        visibleKeys = []
        copiedKey = nil
        clipboardNote = nil
        errorByEndpoint = nil
    }

    /// Explicit user gesture only (ADR-0014). Toggles off when this endpoint is already revealed.
    func reveal(_ option: EndpointLoginOption) async {
        if revealed?.endpointId == option.endpointId { clearRevealedState(); return }
        revealTimer?.cancel()
        revealTimer = nil
        revealed = nil
        visibleKeys = []
        copiedKey = nil
        clipboardNote = nil
        errorByEndpoint = nil

        requestGen += 1
        let reqGen = requestGen
        guard let reqProfileId = inputs?.profileId else { return }
        loadingEndpointId = option.endpointId

        func stale() -> Bool {
            reqGen != requestGen || inputs?.profileId != reqProfileId || inputs?.isVisible != true || cardCollapsed
        }
        do {
            let res = try await api.revealEndpointLogin(reqProfileId, option.endpointId)
            guard !stale() else { return }
            loadingEndpointId = nil
            revealed = res
            visibleKeys = []
            permissionsById[option.endpointId] = .permitted
            let sleeper = self.sleeper
            revealTimer = Task { [weak self] in
                do { try await sleeper(Self.revealTTL) } catch { return }
                self?.clearRevealedState()
            }
        } catch {
            guard !stale() else { return }
            loadingEndpointId = nil
            let code = error.endpointsRawMessage
            if code == "forbidden" { permissionsById[option.endpointId] = .forbidden }
            errorByEndpoint = LoginError(
                endpointId: option.endpointId,
                message: LoginMessages.loginError(code: code, secretRef: "\(option.namespace)/\(option.secretName)", serviceName: option.serviceName))
        }
    }

    func toggleVisible(_ key: String) {
        if visibleKeys.contains(key) { visibleKeys.remove(key) } else { visibleKeys.insert(key) }
    }

    // MARK: copy

    /// Copies to the pasteboard, then clears it after 60 s only if the user has not copied something
    /// else since (judged by the native pasteboard change count).
    func copyCredential(_ value: String, key: String?) async {
        guard writePasteboard(value) else {
            clipboardNote = "Could not write to clipboard."
            return
        }
        if let key {
            copiedKey = key
            copiedTimer?.cancel()
            let sleeper = self.sleeper
            copiedTimer = Task { [weak self] in
                do { try await sleeper(Self.copiedFlash) } catch { return }
                self?.copiedKey = nil
            }
        }
        let count: Int?
        do { count = try await api.clipboardChangeCount() } catch { count = nil }
        guard let count else {
            clipboardNote = "Copied to clipboard (will NOT auto-clear; macOS clipboard managers may retain copied secrets)."
            return
        }
        clipboardNote = "Copied to clipboard (clears after 60s if unchanged; macOS clipboard managers may retain copied secrets)."
        // Deliberately detached from `self`: the clear must still run if the tab goes away.
        let api = self.api, sleeper = self.sleeper
        Task {
            do { try await sleeper(Self.clipboardClearDelay) } catch { return }
            _ = try? await api.clearClipboardIfChangeCount(count)
        }
    }
}
