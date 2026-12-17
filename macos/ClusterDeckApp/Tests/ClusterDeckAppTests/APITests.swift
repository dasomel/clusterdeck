import XCTest
@testable import ClusterDeckApp

final class APITests: XCTestCase {
    private func args(_ call: MockBackend.Call) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(call.argsJson.utf8)) as? [String: Any])
    }

    func testArgsUseSnakeCaseNamesAndOmitNil() async throws {
        let mock = MockBackend()
        mock.stub("probe_profile_hosts", json: "[]")
        let api = ClusterDeckAPI(backend: mock)
        _ = try await api.probeProfileHosts("p1")
        _ = try await api.probeProfileHosts("p1", "pw")
        let calls = mock.calls
        XCTAssertEqual(calls[0].command, "probe_profile_hosts")
        XCTAssertEqual(try args(calls[0]).keys.sorted(), ["profile_id"])
        XCTAssertEqual(try args(calls[1])["password"] as? String, "pw")
    }

    func testConnectProfileOptionalArgs() async throws {
        let mock = MockBackend()
        mock.stub("connect_profile", json: #"{"hosts":[],"aliases_written":false,"kubeconfig":null,"verification":{"ssh":false,"kubeconfig":false,"kubernetes":false},"endpoints":[],"errors":[]}"#)
        let api = ClusterDeckAPI(backend: mock)
        let r = try await api.connectProfile("p", nil, "pw")
        XCTAssertFalse(r.verification.ssh)
        let a = try args(mock.calls[0])
        XCTAssertNil(a["bootstrap_password"])
        XCTAssertEqual(a["password"] as? String, "pw")
        XCTAssertEqual(a["profile_id"] as? String, "p")
    }

    func testSaveProfileEncodesProfileSnakeCaseAndDecodesNullResult() async throws {
        let mock = MockBackend()
        mock.stub("save_profile", json: "null")
        let api = ClusterDeckAPI(backend: mock)
        let result = try await api.saveProfile(Profile(id: "p", name: "P"))
        XCTAssertNil(result)
        let a = try args(mock.calls[0])
        let p = try XCTUnwrap(a["profile"] as? [String: Any])
        XCTAssertEqual(p["host_mapping"] as? String, "off")
        XCTAssertNil(a["base_fingerprint"])
    }

    func testVoidAndNullableResults() async throws {
        let mock = MockBackend()
        let api = ClusterDeckAPI(backend: mock)
        try await api.generateAliases("p")
        try await api.setCurrentContext("ctx")
        XCTAssertEqual(try args(mock.calls[1])["context_name"] as? String, "ctx")
        mock.stub("get_profile_status", json: "null")
        let s = try await api.getProfileStatus("p")
        XCTAssertNil(s)
        mock.stub("open_ssh_session", json: "null")
        let o = try await api.openSshSession("p", "h")
        XCTAssertNil(o)
        mock.stub("clipboard_change_count", json: "42")
        let n = try await api.clipboardChangeCount()
        XCTAssertEqual(n, 42)
    }

    func testPlanArgs() async throws {
        let mock = MockBackend()
        mock.stub("plan_local_runtime_delete", json: #"{"targets":[],"stale_entries":[]}"#)
        let api = ClusterDeckAPI(backend: mock)
        _ = try await api.planLocalRuntimeDelete(.vagrant, "n", nil)
        let a = try args(mock.calls[0])
        XCTAssertEqual(a["provider"] as? String, "vagrant")
        XCTAssertEqual(a["instance_name"] as? String, "n")
        XCTAssertNil(a["project_dir"])
    }

    func testErrorsPreserveRawMessageAndTranslateCodes() async {
        let mock = MockBackend()
        mock.stubError("reveal_endpoint_login", message: "forbidden_caller")
        mock.stubError("verify_profile", message: "ssh: connect to host failed")
        let api = ClusterDeckAPI(backend: mock)
        do { _ = try await api.revealEndpointLogin("p", "e"); XCTFail("expected throw") } catch let e as APIError {
            XCTAssertEqual(e.message, "forbidden_caller")
            XCTAssertNotEqual(e.localizedDescription, "forbidden_caller")
        } catch { XCTFail("\(error)") }
        do { _ = try await api.verifyProfile("p"); XCTFail("expected throw") } catch let e as APIError {
            XCTAssertEqual(e.message, "ssh: connect to host failed")
            XCTAssertEqual(e.localizedDescription, "ssh: connect to host failed")
        } catch { XCTFail("\(error)") }
    }

    func testBadResponseBecomesAPIError() async {
        let mock = MockBackend()
        mock.stub("list_profiles", json: #"{"nope":1}"#)
        do { _ = try await ClusterDeckAPI(backend: mock).listProfiles(); XCTFail() } catch is APIError {} catch { XCTFail("\(error)") }
    }
}
