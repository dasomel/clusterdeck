import XCTest
@testable import ClusterDeckApp

@MainActor
final class KubeconfigTests: XCTestCase {
    private func make() -> (MockBackend, ClusterDeckAPI, StatusStore) {
        let mock = MockBackend()
        return (mock, ClusterDeckAPI(backend: mock), StatusStore())
    }

    private let profileJSON = #"{"id":"p1","name":"Demo","hosts":[],"bastion":null,"bootstrap":{"enabled":false,"retries":1,"retry_delay_secs":1},"kubeconfig":null,"host_mapping":"off","trusted_cas":[{"secret_ref":"ref-1","fingerprint_sha256":"aa","fingerprint_sha1":"bb","subject_cn":"Test CA","not_after":"2030-01-01","trusted_at":"2026-01-01T00:00:00Z"},{"secret_ref":"ref-2","fingerprint_sha256":"cc","fingerprint_sha1":"dd","subject_cn":"","not_after":"","trusted_at":""}]}"#

    func testReloadLoadsAllAndBuildsMeta() async {
        let (mock, api, status) = make()
        mock.stub("get_user_kubeconfig_details", json: #"{"path":"/x/config","exists":true,"size_bytes":10,"current_context":"ctx-a","contexts":[{"name":"ctx-a","cluster":"c","user":"u","server":"https://example.invalid","is_current":true}],"raw_yaml":null}"#)
        mock.stub("list_kubeconfig_backups", json: #"[{"filename":"config-1","path":"/x/bak/config-1","size_bytes":5,"modified_at":"now"}]"#)
        mock.stub("list_managed_profile_kubeconfigs", json: "[]")
        mock.stub("list_profiles", json: "[\(profileJSON)]")
        let model = KubeconfigModel()
        await model.reload(api: api, status: status)
        XCTAssertFalse(model.loading)
        XCTAssertEqual(model.backups.count, 1)
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertEqual(model.metaText, "~/.kube/config (1 contexts, current: ctx-a)")
        XCTAssertTrue(mock.calls.contains { $0.command == "get_user_kubeconfig_details" && $0.argsJson.contains("false") })
        XCTAssertNil(status.statusMessage)
    }

    func testReloadFailurePushesError() async {
        let (mock, api, status) = make()
        mock.stubError("list_profiles", message: "boom")
        mock.stub("get_user_kubeconfig_details", json: #"{"path":"p","exists":false,"size_bytes":0,"current_context":null,"contexts":[],"raw_yaml":null}"#)
        mock.stub("list_kubeconfig_backups", json: "[]")
        mock.stub("list_managed_profile_kubeconfigs", json: "[]")
        let model = KubeconfigModel()
        await model.reload(api: api, status: status)
        XCTAssertEqual(status.statusMessage?.type, .error)
        XCTAssertEqual(status.statusMessage?.details, ["boom"])
        XCTAssertEqual(model.metaText, "~/.kube/config (does not exist)")
    }

    func testSwitchAndDeleteContext() async {
        let (mock, api, status) = make()
        let ok = await KubeconfigActions.switchContext("ctx-b", api: api, status: status)
        XCTAssertTrue(ok)
        XCTAssertEqual(status.statusMessage?.title, "Switched to context: ctx-b")
        XCTAssertTrue(mock.calls.last!.argsJson.contains("ctx-b"))
        mock.stubError("delete_user_kube_context", message: "nope")
        let bad = await KubeconfigActions.deleteContext("ctx-b", api: api, status: status)
        XCTAssertFalse(bad)
        XCTAssertEqual(status.statusMessage?.title, "Failed to delete context")
    }

    func testMoveCurrentConfigMessaging() async {
        let (mock, api, status) = make()
        mock.stub("backup_kubeconfig", json: #"{"backed_up":true,"backup_path":"/x/bak/c","message":"moved"}"#)
        _ = await KubeconfigActions.moveCurrentConfig(api: api, status: status)
        XCTAssertEqual(status.statusMessage?.type, .success)
        XCTAssertEqual(status.statusMessage?.details, ["moved"])
        XCTAssertTrue(mock.calls.last!.argsJson.contains("\"move_file\":true"))
        mock.stub("backup_kubeconfig", json: #"{"backed_up":false,"backup_path":null,"message":"none"}"#)
        _ = await KubeconfigActions.moveCurrentConfig(api: api, status: status)
        XCTAssertEqual(status.statusMessage?.type, .warning)
        XCTAssertEqual(status.statusMessage?.title, "No ~/.kube/config to backup")
    }

    func testRestoreShowsCoreMessageAndDeleteBackup() async {
        let (mock, api, status) = make()
        mock.stub("restore_kubeconfig_backup", json: #"{"backed_up":true,"backup_path":"/x","message":"Restored; previous config saved as safety backup"}"#)
        let ok = await KubeconfigActions.restore("config-1", api: api, status: status)
        XCTAssertTrue(ok)
        XCTAssertEqual(status.statusMessage?.details, ["Restored; previous config saved as safety backup"])
        mock.stubError("delete_kubeconfig_backup", message: "denied")
        let bad = await KubeconfigActions.deleteBackup("config-1", api: api, status: status)
        XCTAssertFalse(bad)
        XCTAssertEqual(status.statusMessage?.type, .error)
    }

    func testTrustedCaEntriesAndRemove() async throws {
        let (mock, api, status) = make()
        let profiles = try ClusterDeckJSON.decode([Profile].self, from: "[\(profileJSON)]")
        let entries = TrustedCaEntry.all(in: profiles)
        XCTAssertEqual(entries.map(\.displayName), ["Test CA", "ref-2"])
        XCTAssertEqual(entries[0].id, "p1-ref-1")
        let ok = await KubeconfigActions.removeCa(entries[0], api: api, status: status)
        XCTAssertTrue(ok)
        XCTAssertEqual(status.statusMessage?.title, "CA Trust Removed")
        XCTAssertEqual(status.statusMessage?.details, ["Test CA removed from profile \"Demo\"."])
        XCTAssertTrue(mock.calls.last!.argsJson.contains("ref-1"))
        mock.stubError("remove_ca_cmd", message: "keychain denied")
        let bad = await KubeconfigActions.removeCa(entries[1], api: api, status: status)
        XCTAssertFalse(bad)
        XCTAssertEqual(status.statusMessage?.title, "CA Remove failed")
    }

    func testLoadRawRequestsIncludeRaw() async {
        let (mock, api, status) = make()
        mock.stub("get_user_kubeconfig_details", json: #"{"path":"p","exists":true,"size_bytes":1,"current_context":null,"contexts":[],"raw_yaml":"apiVersion: v1"}"#)
        let raw = await KubeconfigActions.loadRaw(api: api, status: status)
        XCTAssertEqual(raw, "apiVersion: v1")
        XCTAssertTrue(mock.calls.last!.argsJson.contains("\"include_raw\":true"))
    }
}
