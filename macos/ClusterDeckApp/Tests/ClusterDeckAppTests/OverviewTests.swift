import XCTest
@testable import ClusterDeckApp

@MainActor
final class OverviewTests: XCTestCase {
    private func profileJSON(_ id: String, hosts: Int = 1, kube: Bool = true) -> String {
        let h = (0..<hosts).map { #"{"name":"n\#($0)","address":"192.0.2.\#($0 + 1)","port":22,"user":"u","identity_file":null,"auth":"key"}"# }.joined(separator: ",")
        let k = kube ? #"{"remote_path":"/r","control_plane":"n0","local_path":"/l","context":"c"}"# : "null"
        return #"{"id":"\#(id)","name":"\#(id)","hosts":[\#(h)],"bastion":null,"bootstrap":{"enabled":false,"retries":1,"retry_delay_secs":1},"kubeconfig":\#(k),"host_mapping":"off","trusted_cas":[]}"#
    }

    private func decodeProfiles(_ ids: [(String, Int, Bool)]) throws -> [Profile] {
        let json = "[" + ids.map { profileJSON($0.0, hosts: $0.1, kube: $0.2) }.joined(separator: ",") + "]"
        return try ClusterDeckJSON.decoder.decode([Profile].self, from: Data(json.utf8))
    }

    func testLoadStatusesToleratesFailuresAndDerivesAttention() async throws {
        let profiles = try decodeProfiles([("a", 1, true), ("b", 1, true), ("c", 0, false)])
        let mock = MockBackend()
        mock.setHandler { cmd, args in
            guard cmd == "get_profile_status" else { return nil }
            if args.contains(#""a""#) { return .success(#"{"ssh":false,"kubeconfig":false,"kubernetes":false}"#) }
            return .failure(APIError(message: "boom"))
        }
        let model = OverviewModel()
        let sessions = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        await model.loadStatuses(profiles: profiles, sessions: sessions)
        XCTAssertFalse(model.loadingStatuses)
        XCTAssertNotNil(sessions.existing("a")?.status)
        XCTAssertNil(sessions.existing("b")?.status)
        let items = model.attention(profiles: profiles, inventory: nil, sessions: sessions)
        XCTAssertEqual(items.map(\.id).sorted(), ["profile-a-ssh-unreachable", "profile-c-no-hosts"])
        XCTAssertEqual(items.first { $0.id == "profile-a-ssh-unreachable" }?.severity, .fail)
    }

    func testLoadStatusesNoopWithoutProfiles() async {
        let mock = MockBackend()
        let model = OverviewModel()
        await model.loadStatuses(profiles: [], sessions: ClusterSessionsStore(api: ClusterDeckAPI(backend: mock)))
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testFleetRowSubtitle() throws {
        let p = try decodeProfiles([("a", 2, true)])[0]
        XCTAssertEqual(FleetRow.subtitle(profile: p, status: nil), "2 hosts · direct")
        let st = VerificationResult(ssh: true, kubeconfig: true, kubernetes: true, nodeCount: 2, kubernetesVersion: "v1.30.0", apiEndpoint: nil, lastVerified: nil)
        XCTAssertEqual(FleetRow.subtitle(profile: p, status: st), "2 hosts · direct · v1.30.0")
        let one = try decodeProfiles([("b", 1, false)])[0]
        XCTAssertEqual(FleetRow.subtitle(profile: one, status: nil), "1 host · direct")
    }

    func testInfraGlancePhaseOrder() {
        XCTAssertEqual(InfraGlance.phase(inventory: nil, loading: true, error: "x"), .loading)
        XCTAssertEqual(InfraGlance.phase(inventory: nil, loading: false, error: "x"), .failed("x"))
        XCTAssertEqual(InfraGlance.phase(inventory: nil, loading: false, error: nil), .empty)
    }

    func testAttentionActionTitles() {
        let c = AttentionItem(id: "1", severity: .warn, message: "m", target: .clusters, profileId: "a")
        let i = AttentionItem(id: "2", severity: .warn, message: "m", target: .infrastructure)
        XCTAssertEqual(AttentionList.actionTitle(c), "Open cluster")
        XCTAssertEqual(AttentionList.actionTitle(i), "Open infrastructure")
    }

    func testMenuBarHealth() throws {
        let p = try decodeProfiles([("a", 1, true), ("e", 0, false)])
        func st(_ ssh: Bool, _ k: Bool) -> VerificationResult {
            VerificationResult(ssh: ssh, kubeconfig: k, kubernetes: k, nodeCount: nil, kubernetesVersion: nil, apiEndpoint: nil, lastVerified: nil)
        }
        XCTAssertEqual(MenuBarHealth.derive(profile: p[0], status: nil), .unknown)
        XCTAssertEqual(MenuBarHealth.derive(profile: p[0], status: st(false, false)), .failing)
        XCTAssertEqual(MenuBarHealth.derive(profile: p[0], status: st(true, false)), .warning)
        XCTAssertEqual(MenuBarHealth.derive(profile: p[0], status: st(true, true)), .healthy)
        XCTAssertEqual(MenuBarHealth.derive(profile: p[1], status: nil), .warning)
    }

    func testSessionsStoreLoadsStatuses() async throws {
        let p = try decodeProfiles([("a", 1, true)])
        let mock = MockBackend()
        mock.stub("get_profile_status", json: #"{"ssh":true,"kubeconfig":true,"kubernetes":true}"#)
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        await store.refreshStatuses(p)
        XCTAssertEqual(store.health(p[0]), .healthy)
    }
}
