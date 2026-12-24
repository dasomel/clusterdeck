import XCTest
@testable import ClusterDeckApp

@MainActor
final class PaletteTests: XCTestCase {
    private func profile(_ id: String, name: String? = nil, auth: AuthMode = .key, bootstrap: Bool = false,
                         kubeconfig: Bool = true, hosts: [String] = ["w1", "cp"]) -> Profile {
        Profile(id: id, name: name ?? id,
                hosts: hosts.map { Host(name: $0, address: "192.0.2.1", user: "u", auth: auth) },
                bootstrap: BootstrapPolicy(enabled: bootstrap),
                kubeconfig: kubeconfig ? KubeconfigSource(remotePath: "r", controlPlane: "cp", localPath: "l", context: "source-ctx") : nil)
    }

    private func actions(_ items: [PaletteItem]) -> [PaletteAction] { items.map(\.action) }

    // MARK: ranking

    func testRankingPrefersPrefixThenWordStartThenScattered() {
        XCTAssertEqual(PaletteIndex.score("prod", in: "production"), 100)
        XCTAssertEqual(PaletteIndex.score("prod", in: "connect prod-eu"), 80)
        XCTAssertEqual(PaletteIndex.score("rod", in: "connect prod-eu"), 50)
        let scattered = PaletteIndex.score("cnt", in: "connect prod")
        XCTAssertNotNil(scattered)
        XCTAssertLessThan(scattered!, 50)
        XCTAssertNil(PaletteIndex.score("onp", in: "connect prod"), "a scattered match must start on a word")
        XCTAssertNil(PaletteIndex.score("cz", in: "connect prod"))
        XCTAssertNil(PaletteIndex.score("az", in: "a very long sentence that ends in z"), "widely scattered letters are noise")
    }

    func testEveryWordMustMatchAndVerbPlusClusterFindsTheAction() {
        let items = PaletteIndex.build(profiles: [profile("prod"), profile("staging")])
        XCTAssertEqual(PaletteIndex.rank("conn stag", items).first?.action, .connect("staging"))
        XCTAssertEqual(PaletteIndex.rank("diag prod", items).first?.action, .diagnose("prod"))
        XCTAssertEqual(PaletteIndex.rank("prod", items).first?.action, .openCluster("prod"))
        XCTAssertEqual(PaletteIndex.rank("setti", items).first?.action, .goTo(.settings))
        XCTAssertEqual(PaletteIndex.rank("doctor prod", items).map(\.action), [.diagnose("prod")])
        XCTAssertTrue(PaletteIndex.rank("zzzz", items).isEmpty)
    }

    func testEmptyQueryShowsSelectedClusterActionsFirstAndNoSecondaryActions() {
        let items = PaletteIndex.build(profiles: [profile("a"), profile("b")], selectedId: "b")
        let shown = actions(PaletteIndex.rank("  ", items))
        XCTAssertEqual(Array(shown.prefix(4)), [.connect("b"), .test("b"), .diagnose("b"), .openSsh("b", host: "cp")])
        XCTAssertEqual(Array(shown.dropFirst(4).prefix(2)), [.openCluster("b"), .openCluster("a")])
        XCTAssertTrue(shown.contains(.newCluster) && shown.contains(.refresh) && shown.contains(.goTo(.overview)))
        XCTAssertFalse(shown.contains(.connect("a")))
        XCTAssertFalse(shown.contains(.copyContext("b")))
    }

    // MARK: availability

    func testContextCopyUsesTheMergedContextNameAndNeedsAKubeconfig() {
        let items = actions(PaletteIndex.build(profiles: [profile("a"), profile("bare", kubeconfig: false)]))
        XCTAssertTrue(items.contains(.copyContext("a")) && items.contains(.copyKubectl("a")))
        XCTAssertFalse(items.contains(.copyContext("bare")) || items.contains(.copyKubectl("bare")))
        XCTAssertEqual(ClusterAvailability(profile("a"), busy: false).contextName, "a")
    }

    func testBusyAndHostlessProfilesLoseTheActionsTheyCannotRun() {
        let busy = actions(PaletteIndex.build(profiles: [profile("a")], facts: ["a": PaletteClusterFacts(busy: true)]))
        XCTAssertFalse(busy.contains(.connect("a")) || busy.contains(.test("a")) || busy.contains(.diagnose("a")))
        XCTAssertTrue(busy.contains(.openCluster("a")))
        let empty = actions(PaletteIndex.build(profiles: [profile("e", hosts: [])]))
        XCTAssertFalse(empty.contains(.connect("e")) || empty.contains(.test("e")))
        XCTAssertTrue(empty.contains(.diagnose("e")))
    }

    func testEndpointsBecomeBrowserActionsOncePerHost() {
        let facts = ["a": PaletteClusterFacts(endpointHosts: ["app.example.invalid", "app.example.invalid"])]
        let items = actions(PaletteIndex.build(profiles: [profile("a")], facts: facts))
        XCTAssertEqual(items.filter { $0 == .openUrl("a", url: "https://app.example.invalid") }.count, 1)
    }

    func testNoItemOffersServiceLogin() {
        let facts = ["a": PaletteClusterFacts(endpointHosts: ["keycloak.example.invalid"])]
        let items = PaletteIndex.build(profiles: [profile("a", auth: .password, bootstrap: true)], facts: facts)
        for query in ["login", "credential", "reveal"] {
            XCTAssertTrue(PaletteIndex.rank(query, items).isEmpty, query)
        }
    }

    // MARK: running actions

    private final class Spy { var windows = 0; var copied: [String] = [] }

    private func harness(_ surface: ClusterCommands.Surface, _ list: [Profile]) async throws
        -> (ClusterCommands, MockBackend, AppStores, Spy) {
        let mock = MockBackend()
        mock.stub("list_profiles", json: try ClusterDeckJSON.encodeToString(list))
        mock.stub("list_invalid_profiles_cmd", json: "[]")
        let stores = AppStores(api: ClusterDeckAPI(backend: mock))
        stores.profiles.onProfilesChanged = nil
        await stores.profiles.reload()
        let spy = Spy()
        var commands = ClusterCommands(surface: surface, profiles: stores.profiles, sections: stores.section,
                                       sessions: stores.sessions, status: stores.status)
        commands.showWindow = { spy.windows += 1 }
        commands.copy = { spy.copied.append($0) }
        return (commands, mock, stores, spy)
    }

    private func called(_ mock: MockBackend, _ command: String) -> Bool { mock.calls.contains { $0.command == command } }

    func testPasswordAndBootstrapProfilesRouteToTheWindowInsteadOfConnecting() async throws {
        for p in [profile("pw", auth: .password), profile("boot", bootstrap: true)] {
            let (commands, mock, stores, spy) = try await harness(.menuBar, [p])
            await commands.perform(.connect(p.id))
            XCTAssertEqual(stores.section.section, .clusters)
            XCTAssertEqual(stores.section.focusConnectFor, p.id)
            XCTAssertEqual(spy.windows, 1)
            XCTAssertFalse(called(mock, "connect_profile"))
        }
    }

    func testKeyAuthConnectRunsInPlaceFromTheMenuBarAndRevealsFromThePalette() async throws {
        let (menu, menuMock, _, menuSpy) = try await harness(.menuBar, [profile("k")])
        await menu.perform(.connect("k"))
        XCTAssertTrue(called(menuMock, "connect_profile"))
        XCTAssertEqual(menuSpy.windows, 0)
        let (palette, paletteMock, stores, paletteSpy) = try await harness(.palette, [profile("k")])
        await palette.perform(.connect("k"))
        XCTAssertTrue(called(paletteMock, "connect_profile"))
        XCTAssertEqual(paletteSpy.windows, 1)
        XCTAssertNil(stores.section.focusConnectFor)
    }

    func testTestOfAPasswordProfileAsksInTheWindow() async throws {
        let (commands, mock, stores, _) = try await harness(.palette, [profile("pw", auth: .password)])
        await commands.perform(.test("pw"))
        XCTAssertEqual(stores.section.focusConnectFor, "pw")
        XCTAssertFalse(called(mock, "probe_profile_hosts"))
    }

    func testCopyKubectlCommand() async throws {
        let (commands, _, _, spy) = try await harness(.menuBar, [profile("a")])
        await commands.perform(.copyKubectl("a"))
        await commands.perform(.copyContext("a"))
        XCTAssertEqual(spy.copied, ["kubectl --context a", "a"])
        XCTAssertEqual(spy.windows, 0)
    }

    func testNewClusterRequestSurvivesAClustersScreenThatMountsLater() async throws {
        let (commands, _, stores, _) = try await harness(.palette, [])
        stores.section.setSection(.overview)
        await commands.perform(.newCluster)
        XCTAssertEqual(stores.section.section, .clusters)
        XCTAssertTrue(stores.section.takeNewClusterRequest())
        XCTAssertFalse(stores.section.takeNewClusterRequest())
    }

    // MARK: cockpit

    func testCockpitStatusPrefersLiveStepThenLastResultThenHealth() {
        func derive(connecting: Bool = false, testing: Bool = false, step: String? = nil, outcome: ConnectOutcome? = nil,
                    verified: String? = nil) -> CockpitStatus {
            CockpitStatus.derive(connecting: connecting, testing: testing, step: step, outcome: outcome, health: .healthy,
                                 lastVerified: verified, now: Date(timeIntervalSince1970: 7200))
        }
        XCTAssertEqual(derive(connecting: true, step: "Fetching kubeconfig", outcome: .failed),
                       CockpitStatus(text: "Fetching kubeconfig", running: true))
        XCTAssertEqual(derive(testing: true).text, "Testing…")
        XCTAssertEqual(derive(outcome: .failed).text, "Connect failed")
        XCTAssertEqual(derive().text, "Healthy")
        XCTAssertEqual(derive(verified: "1970-01-01T01:00:00Z").text, "Healthy · verified 1h ago")
        XCTAssertEqual(CockpitStatus.summary([.healthy, .failing, .healthy]), "1 unreachable · 2 healthy")
    }

    func testCockpitActionAvailability() {
        let ready = ClusterAvailability(profile("a"), busy: false)
        XCTAssertEqual(ready.sshHosts, ["cp", "w1"])
        XCTAssertTrue(ready.canConnect && ready.canDiagnose)
        XCTAssertEqual(ready.route, .direct)
        let busy = ClusterAvailability(profile("a"), busy: true)
        XCTAssertFalse(busy.canConnect || busy.canDiagnose)
        XCTAssertEqual(busy.sshHosts, ["cp", "w1"])
        XCTAssertEqual(ClusterAvailability(profile("p", auth: .password), busy: false).route, .mainWindow)
    }

    func testConnectAllFailingSkipsPasswordAndHealthyClusters() async throws {
        let list = [profile("down"), profile("pw", auth: .password), profile("fine")]
        let (_, mock, stores, _) = try await harness(.menuBar, list)
        for id in ["down", "pw"] {
            stores.sessions.session(for: list.first { $0.id == id }!).connectOutcome = .failed
        }
        XCTAssertEqual(stores.sessions.failingDirect(list).map(\.id), ["down"])
        await stores.sessions.connectFailing(list)
        let connects = mock.calls.filter { $0.command == "connect_profile" }
        XCTAssertEqual(connects.count, 1)
        XCTAssertTrue(connects.first?.argsJson.contains("down") == true)
        XCTAssertFalse(stores.sessions.connectingAll)
    }

    // MARK: connect-all batch

    /// Failing key-auth clusters a, b, c. `during` runs on the main actor while "a" is connecting.
    private func batch(_ json: String? = nil, during: @escaping @MainActor (AppStores, MockBackend) async -> Void = { _, _ in })
        async throws -> [String] {
        let list = [profile("a"), profile("b"), profile("c")]
        let (_, mock, stores, _) = try await harness(.menuBar, list)
        for p in list { stores.sessions.session(for: p).connectOutcome = .failed }
        let gate = DispatchSemaphore(value: 0)
        let ok = json ?? #"{"hosts":[{"host":"cp","reachable":true,"detail":""}],"aliases_written":true,"kubeconfig":null,"verification":{"ssh":true,"kubeconfig":true,"kubernetes":true},"endpoints":[],"errors":[]}"#
        mock.setHandler { cmd, args in
            guard cmd == "connect_profile" else { return nil }
            if args.contains("\"a\"") { gate.wait() }
            return .success(ok)
        }
        let run = Task { await stores.sessions.connectFailing(list) }
        while !called(mock, "connect_profile") { try await Task.sleep(for: .milliseconds(5)) }
        await during(stores, mock)
        gate.signal()
        await run.value
        XCTAssertFalse(stores.sessions.connectingAll)
        XCTAssertFalse(stores.sessions.cancellingAll)
        return connected(mock)
    }

    private func connected(_ mock: MockBackend) -> [String] {
        mock.calls.filter { $0.command == "connect_profile" }
            .compactMap { call in ["a", "b", "c"].first { call.argsJson.contains("\"\($0)\"") } }
    }

    private func reload(_ stores: AppStores, _ mock: MockBackend, _ list: [Profile]) async {
        mock.stub("list_profiles", json: (try? ClusterDeckJSON.encodeToString(list)) ?? "[]")
        await stores.profiles.reload()
    }

    func testBatchConnectsEveryFailingClusterInOrder() async throws {
        let done = try await batch()
        XCTAssertEqual(done, ["a", "b", "c"])
    }

    func testBatchReReadsProfilesEditedOrDeletedMidRun() async throws {
        var sessionsStore: ClusterSessionsStore?
        let done = try await batch { stores, mock in
            sessionsStore = stores.sessions
            // b is renamed; c is gone.
            await self.reload(stores, mock, [self.profile("a"), self.profile("b", name: "renamed")])
        }
        XCTAssertEqual(done, ["a", "b"])
        XCTAssertEqual(sessionsStore?.existing("b")?.profile?.name, "renamed", "the old snapshot must not return")
    }

    func testBatchSkipsAProfileThatNowNeedsAPassword() async throws {
        let done = try await batch { stores, mock in
            await self.reload(stores, mock, [self.profile("a"), self.profile("b", auth: .password), self.profile("c")])
        }
        XCTAssertEqual(done, ["a", "c"])
    }

    func testBatchRejectsReentryAndOtherConnectsAndCanBeCancelled() async throws {
        let done = try await batch { stores, mock in
            let b = stores.profiles.profiles[1]
            XCTAssertTrue(stores.sessions.session(for: b).connectLocked)
            XCTAssertTrue(stores.sessions.isBlocked(.retryConnect, profileId: "b"))
            await stores.sessions.connectFailing(stores.profiles.profiles)
            await stores.sessions.connect(b)
            await stores.sessions.session(for: b).connect()
            XCTAssertEqual(self.connected(mock), ["a"])
            stores.sessions.cancelConnectFailing()
            XCTAssertTrue(stores.sessions.cancellingAll)
        }
        XCTAssertEqual(done, ["a"])
    }

    func testBatchStopsAtTheFirstFailure() async throws {
        let done = try await batch(#"{"hosts":[{"host":"cp","reachable":true,"detail":""}],"aliases_written":true,"kubeconfig":null,"verification":{"ssh":true,"kubeconfig":true,"kubernetes":true},"endpoints":[],"errors":["administrator prompt cancelled"]}"#)
        XCTAssertEqual(done, ["a"])
    }

    // MARK: selection

    func testSelectionFollowsItsItemWhenTheListChanges() {
        let before = PaletteIndex.rank("", PaletteIndex.build(profiles: [profile("a"), profile("b")]))
        var selection = PaletteSelection()
        selection.resolve(in: before)
        XCTAssertEqual(selection.id, before.first?.id)
        selection.id = .openCluster("b")
        let after = PaletteIndex.rank("", PaletteIndex.build(profiles: [profile("b"), profile("a")], selectedId: "b"))
        selection.resolve(in: after)
        XCTAssertEqual(selection.id, .openCluster("b"))
        XCTAssertEqual(selection.index(in: after).map { after[$0].action }, .openCluster("b"))
        let gone = PaletteIndex.rank("", PaletteIndex.build(profiles: [profile("a")]))
        selection.resolve(in: gone)
        XCTAssertEqual(selection.id, gone.first?.id)
        selection.move(-1, in: gone)
        XCTAssertEqual(selection.id, gone.last?.id)
        selection.resolve(in: [])
        XCTAssertNil(selection.id)
        XCTAssertNil(selection.index(in: []))
    }

    // MARK: diagnose / SSH availability

    func testDiagnoseAndSshAvailability() {
        let busy = actions(PaletteIndex.build(profiles: [profile("a")], facts: ["a": PaletteClusterFacts(busy: true)]))
        XCTAssertFalse(busy.contains(.diagnose("a")))
        XCTAssertTrue(busy.contains(.openSsh("a", host: "cp")) && busy.contains(.openSsh("a", host: "w1")))
        let hostless = actions(PaletteIndex.build(profiles: [profile("e", hosts: [])]))
        XCTAssertFalse(hostless.contains { if case .openSsh = $0 { true } else { false } })
        let locked = actions(PaletteIndex.build(profiles: [profile("a")], facts: ["a": PaletteClusterFacts(connectLocked: true)]))
        XCTAssertFalse(locked.contains(.connect("a")))
        XCTAssertTrue(locked.contains(.diagnose("a")) && locked.contains(.test("a")))
    }

    func testDiagnoseAndOpenSshRunAndClosePalette() async throws {
        let (commands, mock, stores, spy) = try await harness(.palette, [profile("a")])
        stores.section.paletteOpen = true
        await commands.perform(.openSsh("a", host: "cp"))
        XCTAssertTrue(called(mock, "open_ssh_session"))
        XCTAssertFalse(stores.section.paletteOpen)
        await commands.perform(.diagnose("a"))
        XCTAssertEqual(stores.sessions.existing("a")?.doctorPresented, true)
        XCTAssertEqual(spy.windows, 1)
    }
}
