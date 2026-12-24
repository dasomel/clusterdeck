import XCTest
@testable import ClusterDeckApp

@MainActor
final class StoreTests: XCTestCase {
    private let profileJSON = { (id: String) in
        #"{"id":"\#(id)","name":"\#(id)","hosts":[],"bastion":null,"bootstrap":{"enabled":false,"retries":1,"retry_delay_secs":1},"kubeconfig":null,"host_mapping":"off","trusted_cas":[]}"#
    }

    func testProfilesReloadSelectsFirstAndKeepsSelection() async throws {
        let mock = MockBackend()
        mock.stub("list_profiles", json: "[\(profileJSON("a")),\(profileJSON("b"))]")
        mock.stub("list_invalid_profiles_cmd", json: #"[{"key":"k","reason":"r","fingerprint":"f"}]"#)
        let store = ProfilesStore(api: ClusterDeckAPI(backend: mock))
        await store.reload()
        XCTAssertEqual(store.selectedId, "a")
        XCTAssertEqual(store.invalidProfiles.count, 1)
        store.select("b")
        await store.reload()
        XCTAssertEqual(store.selected?.id, "b")
        mock.stub("delete_profile_cmd", json: "null")
        _ = try await store.remove(store.selected!)
        XCTAssertEqual(store.selectedId, "a")
        XCTAssertEqual(store.profiles.map(\.id), ["a"])
        store.bumpTrust("a"); store.bumpTrust("a")
        XCTAssertEqual(store.trustVersion["a"], 2)
    }

    func testProfilesLoadError() async {
        let mock = MockBackend()
        mock.stubError("list_profiles", message: "boom")
        let store = ProfilesStore(api: ClusterDeckAPI(backend: mock))
        await store.reload()
        XCTAssertEqual(store.loadError, "boom")
        XCTAssertFalse(store.loading)
    }

    func testInventoryKeepsPreviousOnFailureAndPersistsDemo() async {
        let defaults = UserDefaults(suiteName: "clusterdeck.tests.\(UUID())")!
        let mock = MockBackend()
        let inv = #"{"mode":"live","timestamp":"t","host":{"platform":"m","architecture":"a","cpu":null,"memory_gib":null},"machines":[],"providers":[],"summary":{"running":0,"cpu":0,"memory_gib":0,"disk_gib":0,"unknown_resources":0,"warnings":[]}}"#
        mock.stub("discover_inventory", json: inv)
        let store = InventoryStore(api: ClusterDeckAPI(backend: mock), defaults: defaults)
        await store.refresh()
        XCTAssertNotNil(store.inventory)
        mock.stubError("discover_inventory", message: "fail")
        await store.refresh()
        XCTAssertNotNil(store.inventory)
        XCTAssertEqual(store.error, "fail")
        await store.setDemo(true)
        XCTAssertTrue(defaults.bool(forKey: InventoryStore.demoKey))
        XCTAssertTrue(mock.calls.last!.argsJson.contains("\"demo\":true"))
    }

    func testStatusStoreAndBusyTracker() async {
        let s = StatusStore()
        s.pushStatus(.warning, "t", ["d"])
        XCTAssertEqual(s.statusMessage?.title, "t")
        s.clearStatus()
        XCTAssertNil(s.statusMessage)

        let b = BusyTracker()
        await b.run("k") {
            XCTAssertTrue(b.isBusy("k"))
            await b.run("k") {}
            XCTAssertTrue(b.isBusy("k"))
        }
        XCTAssertFalse(b.isBusy("k"))
    }

    func testRefreshReachesOnlyTheVisibleSection() {
        let sec = SectionStore(defaults: UserDefaults(suiteName: "clusterdeck.tests.\(UUID())")!)
        for target in AppSection.allCases {
            sec.setSection(target)
            let before = AppSection.allCases.map(sec.refreshToken(for:))
            sec.requestRefresh()
            for (s, old) in zip(AppSection.allCases, before) {
                XCTAssertEqual(sec.refreshToken(for: s), s == target ? old + 1 : old, "\(s) while \(target) is visible")
            }
        }
    }

    func testSwitchingSectionsDoesNotReplayRefresh() {
        let sec = SectionStore(defaults: UserDefaults(suiteName: "clusterdeck.tests.\(UUID())")!)
        sec.requestRefresh()
        let clusters = sec.refreshToken(for: .clusters)
        sec.setSection(.kubeconfig)
        sec.setSection(.clusters)
        XCTAssertEqual(sec.refreshToken(for: .clusters), clusters)
        XCTAssertEqual(sec.refreshToken(for: .kubeconfig), 0)
    }

    func testNewClusterOnlyOnClusters() {
        let sec = SectionStore(defaults: UserDefaults(suiteName: "clusterdeck.tests.\(UUID())")!)
        for target in AppSection.allCases {
            sec.setSection(target)
            let before = sec.newClusterToken
            sec.requestNewCluster()
            XCTAssertEqual(sec.newClusterToken, target == .clusters ? before + 1 : before, "\(target)")
        }
    }

    func testSectionAndThemePersistence() {
        let d = UserDefaults(suiteName: "clusterdeck.tests.\(UUID())")!
        let sec = SectionStore(defaults: d)
        XCTAssertEqual(sec.section, .clusters)
        sec.setSection(.settings)
        XCTAssertTrue(sec.visited.contains(.settings))
        XCTAssertEqual(SectionStore(defaults: d).section, .settings)
        let theme = ThemeStore(defaults: d)
        XCTAssertNil(theme.preferredColorScheme)
        theme.setMode(.dark)
        XCTAssertEqual(ThemeStore(defaults: d).mode, .dark)
        theme.setMode(.system)
        XCTAssertEqual(ThemeStore(defaults: d).mode, .system)
    }
}
