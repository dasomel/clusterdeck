import XCTest
@testable import ClusterDeckApp

@MainActor
final class ClusterSessionsStoreTests: XCTestCase {
    private func profile(_ id: String = "a", auth: AuthMode = .key, bootstrap: Bool = false) -> Profile {
        Profile(id: id, name: id,
                hosts: [Host(name: "h1", address: "192.0.2.1", user: "u", auth: auth)],
                bootstrap: BootstrapPolicy(enabled: bootstrap),
                kubeconfig: KubeconfigSource(remotePath: "r", controlPlane: "h1", localPath: "l", context: "c"))
    }

    private let verified = VerificationResult(ssh: true, kubeconfig: true, kubernetes: true, kubernetesVersion: "v1.30")

    private func session(reachable: [Bool], verification: VerificationResult? = nil) -> SessionResult {
        SessionResult(hosts: reachable.enumerated().map { HostStageResult(host: "h\($0.offset + 1)", reachable: $0.element, detail: "") },
                      verification: verification)
    }

    // MARK: rail

    func testRailDowngradesStaleSuccessWhenSshUnreachable() {
        let steps = Rail.derive(profile: profile(), lastResult: session(reachable: [false]), status: verified)
        XCTAssertEqual(steps.map(\.state), [.ok, .skipped, .fail, .warn, .warn])
        XCTAssertEqual(steps[3].detail, "stale — SSH unreachable")
        XCTAssertEqual(steps[4].detail, "stale — SSH unreachable")
    }

    func testRailShowsOneRunningStep() {
        for (p, activity, expected) in [(profile(), RailActivity.testing, RailStepID.ssh),
                                        (profile(), .connecting, .ssh),
                                        (profile(bootstrap: true), .connecting, .bootstrap)] {
            let steps = Rail.derive(profile: p, lastResult: nil, status: verified, activity: activity)
            XCTAssertEqual(steps.filter { $0.state == .running }.map(\.id), [expected])
        }
        let testing = Rail.derive(profile: profile(), lastResult: nil, status: verified, activity: .testing)
        XCTAssertEqual(testing[4].state, .ok)
    }

    // MARK: session persistence

    func testSessionStatePersistsAcrossSelectionAndIsDroppedOnDelete() {
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: MockBackend()))
        let a = store.session(for: profile("a"))
        a.tab = "endpoints"
        a.lastResult = SessionResult(endpoints: [DiscoveredEndpoint(host: "app.example.invalid", ip: "10.0.0.5", source: "ingress", resourceName: "web")])
        a.sshPassword = "pw"
        a.clearSecrets() // what leaving the detail view does
        _ = store.session(for: profile("b"))
        let again = store.session(for: profile("a"))
        XCTAssertTrue(again === a)
        XCTAssertEqual(again.tab, "endpoints")
        XCTAssertEqual(again.lastResult?.endpoints.count, 1)
        XCTAssertEqual(again.sshPassword, "")
        XCTAssertEqual(store.session(for: profile("b")).tab, "nodes")
        store.prune(keeping: ["b"])
        XCTAssertNil(store.existing("a"))
        XCTAssertNotNil(store.existing("b"))
    }

    func testAppStoresPruneSessionsWhenProfileDisappears() async {
        let mock = MockBackend()
        mock.stub("list_profiles", json: "[]")
        mock.stub("list_invalid_profiles_cmd", json: "[]")
        let stores = AppStores(api: ClusterDeckAPI(backend: mock))
        _ = stores.sessions.session(for: profile("gone"))
        await stores.profiles.reload()
        XCTAssertNil(stores.profiles.loadError)
        XCTAssertNil(stores.sessions.existing("gone"))
    }

    // MARK: menu bar aggregate

    func testWorstStateAggregation() {
        XCTAssertEqual(MenuBarHealth.worst([]), .unknown)
        XCTAssertEqual(MenuBarHealth.worst([.healthy, .healthy]), .healthy)
        XCTAssertEqual(MenuBarHealth.worst([.healthy, .unknown]), .unknown)
        XCTAssertEqual(MenuBarHealth.worst([.unknown, .warning, .healthy]), .warning)
        XCTAssertEqual(MenuBarHealth.worst([.warning, .failing, .healthy]), .failing)
    }

    func testSessionEvidenceOverridesPersistedStatus() {
        let p = profile()
        XCTAssertEqual(MenuBarHealth.derive(profile: p, status: verified, lastResult: session(reachable: [false])), .failing)
        XCTAssertEqual(MenuBarHealth.derive(profile: p, status: verified, connectFailed: true), .failing)
        let down = VerificationResult(ssh: false, kubeconfig: true, kubernetes: true)
        XCTAssertEqual(MenuBarHealth.derive(profile: p, status: down, lastResult: session(reachable: [true])), .healthy)
    }

    // MARK: connect routing

    func testKeyAuthConnectsDirectly() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "boom")
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        XCTAssertEqual(ConnectRoute.of(profile()), .direct)
        await store.connect(profile())
        XCTAssertEqual(mock.calls.filter { $0.command == "connect_profile" }.count, 1)
        XCTAssertEqual(store.existing("a")?.connectOutcome, .failed)
        XCTAssertEqual(store.worstHealth([profile()]), .failing)
    }

    func testPasswordOrBootstrapProfilesGoToMainWindow() async {
        for p in [profile(auth: .password), profile(bootstrap: true)] {
            let mock = MockBackend()
            let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
            XCTAssertEqual(ConnectRoute.of(p), .mainWindow)
            await store.connect(p)
            XCTAssertTrue(mock.calls.isEmpty)
        }
    }

    // MARK: connect concurrency, secrets, evidence freshness

    private let connectJSON = #"{"hosts":[{"host":"h1","reachable":true,"detail":""}],"aliases_written":true,"kubeconfig":null,"verification":{"ssh":true,"kubeconfig":true,"kubernetes":true},"endpoints":[],"errors":[]}"#
    private let healthyJSON = #"{"ssh":true,"kubeconfig":true,"kubernetes":true}"#

    func testConcurrentConnectsCallCoreOnce() async {
        let mock = MockBackend()
        let json = connectJSON
        mock.setHandler { cmd, _ in
            guard cmd == "connect_profile" else { return nil }
            Thread.sleep(forTimeInterval: 0.2)
            return .success(json)
        }
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        let p = profile()
        async let menuBar: Void = store.connect(p)
        async let detail: Void = store.session(for: p).connect()
        _ = await (menuBar, detail)
        XCTAssertEqual(mock.calls.filter { $0.command == "connect_profile" }.count, 1)
        XCTAssertEqual(store.existing("a")?.connectOutcome, .success)
    }

    func testPasswordsClearedAfterConnectSuccessAndFailure() async {
        for succeeds in [true, false] {
            let mock = MockBackend()
            if succeeds { mock.stub("connect_profile", json: connectJSON) }
            else { mock.stubError("connect_profile", message: "boom") }
            let session = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
                .session(for: profile(auth: .password, bootstrap: true))
            session.sshPassword = "ssh-pw"
            session.bootstrapPassword = "boot-pw"
            await session.connect()
            XCTAssertEqual(session.connectOutcome, succeeds ? .success : .failed)
            XCTAssertTrue(mock.calls.contains { $0.command == "connect_profile" && $0.argsJson.contains("boot-pw") })
            XCTAssertEqual(session.sshPassword, "")
            XCTAssertEqual(session.bootstrapPassword, "")
        }
    }

    func testMergeBeforeAnyProbeLeavesHostsUnknown() async {
        let mock = MockBackend()
        mock.stub("merge_kubeconfig_to_system", json: #"{"success":true,"target_path":"t","context_name":"c","clusters_count":1,"contexts_count":1,"backup":null,"message":"ok"}"#)
        mock.stub("get_profile_status", json: healthyJSON)
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        let p = profile()
        let session = store.session(for: p)
        await session.mergeKubeconfig()
        XCTAssertEqual(session.lastResult?.hosts, [])
        XCTAssertEqual(store.health(p), .healthy)
        let steps = Rail.derive(profile: p, lastResult: session.lastResult, status: session.status)
        XCTAssertEqual(steps[4].state, .ok)
    }

    func testProfileRetargetDropsSessionEvidence() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "boom")
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        var p = profile()
        await store.connect(p)
        XCTAssertEqual(store.health(p), .failing)
        p.name = "renamed"
        await store.refreshStatuses([p])
        XCTAssertEqual(store.health(p), .failing)
        p.hosts[0].address = "192.0.2.2"
        await store.refreshStatuses([p])
        XCTAssertNil(store.existing("a")?.connectOutcome)
        XCTAssertEqual(store.health(p), .unknown)
    }

    func testNewerStatusSupersedesSessionEvidence() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "boom")
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        let p = profile()
        await store.refreshStatuses([p])
        await store.connect(p)
        await store.refreshStatuses([p])
        XCTAssertEqual(store.health(p), .failing) // unchanged status is not newer
        mock.stub("get_profile_status", json: healthyJSON)
        await store.refreshStatuses([p])
        XCTAssertEqual(store.health(p), .healthy)
    }

    func testOlderStatusResponseIsDiscarded() async throws {
        let mock = MockBackend()
        let json = healthyJSON
        let order = Counter()
        mock.setHandler { cmd, _ in
            guard cmd == "get_profile_status", order.next() == 1 else { return .success(json) }
            Thread.sleep(forTimeInterval: 0.3)
            return .success("null")
        }
        let session = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock)).session(for: profile())
        let slow = Task { await session.refreshStatus() }
        while mock.calls.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        await session.refreshStatus()
        await slow.value
        XCTAssertNotNil(session.status)
    }

    func testStaleRefreshNeitherRecreatesNorDowngradesSessions() async throws {
        var current = profile()
        current.name = "current"
        let mock = MockBackend()
        mock.stub("list_profiles", json: try ClusterDeckJSON.encodeToString([current]))
        mock.stub("list_invalid_profiles_cmd", json: "[]")
        let stores = AppStores(api: ClusterDeckAPI(backend: mock))
        await stores.profiles.reload()
        XCTAssertNil(stores.profiles.loadError)
        await stores.sessions.refreshStatuses([profile(), profile("deleted")])
        XCTAssertEqual(stores.sessions.existing("a")?.profile?.name, "current")
        XCTAssertNil(stores.sessions.existing("deleted"))
    }

    func testStoreClearsEverySessionsPasswords() {
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: MockBackend()))
        let sessions = ["a", "b"].map { store.session(for: profile($0, auth: .password)) }
        sessions.forEach { $0.sshPassword = "pw"; $0.bootstrapPassword = "pw" }
        store.clearSecrets()
        XCTAssertEqual(sessions.map { $0.sshPassword + $0.bootstrapPassword }, ["", ""])
    }

    func testAttentionFollowsMenuBarHealth() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "boom")
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        let p = profile()
        await store.connect(p)
        let items = OverviewModel().attention(profiles: [p], inventory: nil, sessions: store)
        XCTAssertEqual(items.map(\.id), ["profile-a-connect-failed"])
        XCTAssertEqual(items.map(\.severity), [.fail])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
