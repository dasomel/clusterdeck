import XCTest
@testable import ClusterDeckApp

@MainActor
final class EndpointsModelTests: XCTestCase {
    private var mock: MockBackend!
    private var clock: ControlledSleeper!
    private var pasteboard: PasteboardLog!
    private var model: EndpointsModel!

    override func setUp() async throws {
        mock = MockBackend()
        clock = ControlledSleeper()
        pasteboard = PasteboardLog()
        mock.stub("endpoint_login_options", json: "[\(EndpointsFixtures.optionJSON)]")
        mock.stub("check_endpoint_login", json: EndpointsFixtures.optionJSON)
        mock.stub("reveal_endpoint_login", json: EndpointsFixtures.revealedJSON)
        mock.stub("clipboard_change_count", json: "7")
        mock.stub("clear_clipboard_if_change_count", json: "true")
        makeModel(backend: mock)
    }

    private func makeModel(backend: any ClusterDeckBackend) {
        let pb = pasteboard!
        model = EndpointsModel(api: ClusterDeckAPI(backend: backend), sleeper: clock.sleeper,
                               writePasteboard: { v in pb.writes.append(v); return pb.succeeds })
    }

    private func count(_ command: String) -> Int { mock.calls.filter { $0.command == command }.count }

    private func ready() async {
        model.update(EndpointsFixtures.inputs())
        await model.optionsTask?.value
    }

    private func eventually(_ cond: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 where !cond() { await Task.yield(); try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(cond(), file: file, line: line)
    }

    // MARK: options / permissions

    func testOptionsLoadAndPermissionChecked() async {
        model.update(EndpointsFixtures.inputs())
        XCTAssertNil(model.optionsById["e1"])
        await model.optionsTask?.value
        XCTAssertEqual(model.optionsById["e1"]?.secretName, "svc-secret")
        XCTAssertEqual(model.permissionsById["e1"], .permitted)
        XCTAssertEqual(count("check_endpoint_login"), 1)
    }

    func testOptionsNotLoadedWhenHiddenOrNoEndpoints() async {
        model.update(EndpointsFixtures.inputs(visible: false))
        await model.optionsTask?.value
        model.update(EndpointsFixtures.inputs(endpoints: []))
        await model.optionsTask?.value
        XCTAssertEqual(count("endpoint_login_options"), 0)
        XCTAssertTrue(model.optionsById.isEmpty)
    }

    func testCheckErrorsMapToForbiddenAndUnknown() async {
        mock.stubError("check_endpoint_login", message: " forbidden ")
        await ready()
        XCTAssertEqual(model.permissionsById["e1"], .forbidden)
        mock.stubError("check_endpoint_login", message: "timeout")
        model.update(EndpointsFixtures.inputs(profile: "other"))
        await model.optionsTask?.value
        XCTAssertEqual(model.permissionsById["e1"], .unknown)
    }

    func testOptionsLoadFailureLeavesNoOptions() async {
        mock.stubError("endpoint_login_options", message: "boom")
        await ready()
        XCTAssertTrue(model.optionsById.isEmpty)
        XCTAssertTrue(model.permissionsById.isEmpty)
    }

    // MARK: reveal

    func testRevealOnlyOnExplicitCallAndHoldsCredentialInMemory() async throws {
        await ready()
        XCTAssertEqual(count("reveal_endpoint_login"), 0, "loading options must never reveal credentials")
        await model.reveal(try XCTUnwrap(model.optionsById["e1"]))
        XCTAssertEqual(count("reveal_endpoint_login"), 1)
        XCTAssertEqual(model.revealed?.groups.first?.accounts.first?.password, "not-a-real-secret")
        XCTAssertNil(model.loadingEndpointId)
        XCTAssertTrue(model.visibleKeys.isEmpty, "passwords are masked by default")
        // Redaction: string interpolation of the revealed value must not leak the password.
        XCTAssertFalse("\(String(describing: model.revealed))".contains("not-a-real-secret"))
    }

    func testRevealAutoClearsAfterSixtySeconds() async throws {
        await ready()
        await model.reveal(try XCTUnwrap(model.optionsById["e1"]))
        model.toggleVisible("0:0")
        await clock.waitForSleepers(1)
        XCTAssertEqual(clock.requested.last, .seconds(60))
        XCTAssertNotNil(model.revealed)
        clock.advance(by: .seconds(59))
        XCTAssertNotNil(model.revealed)
        clock.advance(by: .seconds(60))
        await eventually { model.revealed == nil }
        XCTAssertTrue(model.visibleKeys.isEmpty)
    }

    func testRevealTwiceHides() async throws {
        await ready()
        let option = try XCTUnwrap(model.optionsById["e1"])
        await model.reveal(option)
        await model.reveal(option)
        XCTAssertNil(model.revealed)
        XCTAssertEqual(count("reveal_endpoint_login"), 1)
    }

    func testClearedOnProfileVisibilityEndpointChangeAndCardCollapse() async throws {
        await ready()
        let option = try XCTUnwrap(model.optionsById["e1"])

        await model.reveal(option); model.update(EndpointsFixtures.inputs(profile: "other")); await model.optionsTask?.value
        XCTAssertNil(model.revealed)

        await model.reveal(try XCTUnwrap(model.optionsById["e1"])); XCTAssertNotNil(model.revealed)
        model.update(EndpointsFixtures.inputs(profile: "other", visible: false))
        XCTAssertNil(model.revealed, "switching away from the tab clears credentials")

        model.update(EndpointsFixtures.inputs(profile: "other")); await model.optionsTask?.value
        await model.reveal(try XCTUnwrap(model.optionsById["e1"])); XCTAssertNotNil(model.revealed)
        var changed = EndpointsFixtures.endpoint; changed.backendService = "other-svc"
        model.update(EndpointsFixtures.inputs(profile: "other", endpoints: [changed]))
        XCTAssertNil(model.revealed)

        await model.optionsTask?.value
        await model.reveal(try XCTUnwrap(model.optionsById["e1"])); XCTAssertNotNil(model.revealed)
        model.handleCardToggle(open: false)
        XCTAssertNil(model.revealed)
    }

    func testTeardownClearsAndAllowsReload() async throws {
        await ready()
        await model.reveal(try XCTUnwrap(model.optionsById["e1"]))
        model.teardown()
        XCTAssertNil(model.revealed)
        model.update(EndpointsFixtures.inputs())
        await model.optionsTask?.value
        XCTAssertEqual(count("endpoint_login_options"), 2)
    }

    func testStaleRevealResponseIsDiscarded() async throws {
        let gated = GatedBackend(inner: mock, gatedCommand: "reveal_endpoint_login")
        makeModel(backend: gated)
        await ready()
        let option = try XCTUnwrap(model.optionsById["e1"])
        let task = Task { await model.reveal(option) }
        await gated.waitUntilEntered()
        XCTAssertEqual(model.loadingEndpointId, "e1")
        model.update(EndpointsFixtures.inputs(profile: "other"))   // user switched profile mid-request
        gated.release()
        await task.value
        XCTAssertNil(model.revealed, "a response for the previous profile must never be shown")
        XCTAssertNil(model.loadingEndpointId)
        XCTAssertEqual(clock.pendingCount, 0, "no auto-clear timer for a discarded reveal")
    }

    func testRevealErrorCodesUseLoginMessages() async throws {
        await ready()
        let option = try XCTUnwrap(model.optionsById["e1"])
        let cases: [(String, String)] = [
            ("forbidden", "Your credentials for this cluster cannot read ns/svc-secret"),
            ("not_found", "Secret ns/svc-secret (or its credential key) was not found in the cluster"),
            ("forbidden_caller", "This action is only available from the main ClusterDeck window"),
            ("backend_mismatch", "The service behind this endpoint changed; scan endpoints again"),
            ("unsupported_service", "Service svc does not have a supported login secret mapping"),
            ("impersonation_refused", "Service login reveal is refused when kubeconfig uses impersonation (as / as-groups / as-user-extra)"),
            ("timeout", "Timed out after 10s waiting for kubectl while reading ns/svc-secret"),
            ("kubectl_failed", "kubectl failed while reading ns/svc-secret"),
            ("something unexpected", "kubectl failed while reading ns/svc-secret"),
        ]
        for (code, expected) in cases {
            mock.stubError("reveal_endpoint_login", message: code)
            await model.reveal(option)
            XCTAssertEqual(model.errorByEndpoint, .init(endpointId: "e1", message: expected), code)
            XCTAssertNil(model.revealed)
        }
        mock.stubError("reveal_endpoint_login", message: "forbidden")
        await model.reveal(option)
        XCTAssertEqual(model.permissionsById["e1"], .forbidden)
    }

    // MARK: copy

    func testCopyRecordsChangeCountAndClearsAfterSixtySeconds() async {
        await model.copyCredential("not-a-real-secret", key: "0:0")
        XCTAssertEqual(pasteboard.writes, ["not-a-real-secret"])
        XCTAssertEqual(model.copiedKey, "0:0")
        XCTAssertTrue(model.clipboardNote?.contains("clears after 60s") == true)
        XCTAssertEqual(count("clear_clipboard_if_change_count"), 0)
        await clock.waitForSleepers(2)
        clock.advance(by: .milliseconds(1200))
        await eventually { model.copiedKey == nil }
        clock.advance(by: .seconds(60))
        await eventually { self.count("clear_clipboard_if_change_count") == 1 }
        let call = mock.calls.last { $0.command == "clear_clipboard_if_change_count" }
        XCTAssertEqual(call?.argsJson, #"{"expected":7}"#)
    }

    func testEachCopyClearsWithItsOwnChangeCount() async {
        let fresh = MockBackend()
        let counter = LockedCounter()
        fresh.setHandler { cmd, _ in
            switch cmd {
            case "clipboard_change_count": return .success("\(counter.next())")
            case "clear_clipboard_if_change_count": return .success("false")
            default: return nil
            }
        }
        mock = fresh
        makeModel(backend: fresh)
        await model.copyCredential("one", key: nil)
        await model.copyCredential("two", key: nil)
        await clock.waitForSleepers(2)
        clock.advance(by: .seconds(60))
        await eventually { self.count("clear_clipboard_if_change_count") == 2 }
        let args = Set(fresh.calls.filter { $0.command == "clear_clipboard_if_change_count" }.map(\.argsJson))
        XCTAssertEqual(args, [#"{"expected":1}"#, #"{"expected":2}"#])
    }

    func testCopyWithoutChangeCountDoesNotScheduleClear() async {
        mock.stubError("clipboard_change_count", message: "nope")
        await model.copyCredential("x", key: nil)
        XCTAssertTrue(model.clipboardNote?.contains("will NOT auto-clear") == true)
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertEqual(count("clear_clipboard_if_change_count"), 0)
    }

    func testCopyPasteboardFailure() async {
        pasteboard.succeeds = false
        await model.copyCredential("x", key: "0:0")
        XCTAssertEqual(model.clipboardNote, "Could not write to clipboard.")
        XCTAssertNil(model.copiedKey)
        XCTAssertEqual(count("clipboard_change_count"), 0)
    }

    func testClipboardClearSurvivesTeardown() async {
        await model.copyCredential("x", key: nil)
        model.teardown()
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(60))
        await eventually { self.count("clear_clipboard_if_change_count") == 1 }
    }

    func testToggleVisibleIsPerAccount() {
        model.toggleVisible("0:0"); model.toggleVisible("0:1")
        XCTAssertEqual(model.visibleKeys, ["0:0", "0:1"])
        model.toggleVisible("0:0")
        XCTAssertEqual(model.visibleKeys, ["0:1"])
    }

    func testResolvedId() {
        var ep = EndpointsFixtures.endpoint
        XCTAssertEqual(ep.resolvedId, "e1")
        ep.id = nil
        XCTAssertEqual(ep.resolvedId, "ingress:r:app.example.invalid")
        ep.id = ""
        XCTAssertEqual(ep.resolvedId, "ingress:r:app.example.invalid")
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}
