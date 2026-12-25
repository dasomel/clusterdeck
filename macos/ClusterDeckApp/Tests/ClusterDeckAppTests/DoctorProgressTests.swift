import XCTest
@testable import ClusterDeckApp

@MainActor
final class DoctorProgressTests: XCTestCase {
    private func profile(auth: AuthMode = .key, bootstrap: Bool = false, mapping: HostMapping = .off,
                         runtime: LocalRuntimeSource? = nil, zones: [String] = []) -> Profile {
        Profile(id: "lab", name: "Lab",
                hosts: [Host(name: "cp1", address: "192.0.2.10", user: "ops", auth: auth)],
                bootstrap: BootstrapPolicy(enabled: bootstrap),
                kubeconfig: KubeconfigSource(remotePath: "/etc/k.yaml", controlPlane: "cp1", localPath: "/tmp/lab.yaml", context: "lab"),
                hostMapping: mapping, approvedDnsZones: zones, localRuntime: runtime)
    }

    private func make(_ mock: MockBackend, _ p: Profile) -> (ClusterSession, StatusStore) {
        let banner = StatusStore()
        let s = ClusterSession(api: ClusterDeckAPI(backend: mock), banner: banner)
        s.setProfile(p)
        s.progressInterval = .milliseconds(10)
        return (s, banner)
    }

    private let connectJSON = #"{"hosts":[{"host":"cp1","reachable":true,"detail":""}],"aliases_written":true,"kubeconfig":null,"verification":{"ssh":true,"kubeconfig":true,"kubernetes":true},"endpoints":[],"errors":[]}"#
    private let reportJSON = #"{"profile_id":"lab","generated_at":"2026-01-01T00:00:00Z","hops":[{"hop":"vm","status":"skipped","summary":"remote","detail":null,"fixes":[]},{"hop":"ssh","status":"fail","summary":"no key","detail":"a\nb","fixes":[{"action":"bootstrap","label":"Bootstrap","confirm":true}]}]}"#

    private func commands(_ mock: MockBackend) -> [String] { mock.calls.map(\.command) }

    // MARK: decoding

    func testDecodesContractSamples() throws {
        let progress = try ClusterDeckJSON.decode(ConnectProgress.self, from: #"{"events":[{"seq":0,"ts_ms":1735000000000,"step":"ssh","state":"running","message":"SSH to cp1 (10.0.0.5:22)…"}],"next":7,"active":true}"#)
        XCTAssertEqual(progress.events.first?.tsMs, 1_735_000_000_000)
        XCTAssertEqual(progress.events.first?.step, .ssh)
        XCTAssertEqual(progress.next, 7)
        let report = try ClusterDeckJSON.decode(DoctorReport.self, from: reportJSON)
        XCTAssertEqual(report.profileId, "lab")
        XCTAssertEqual(report.hops.map(\.status), [.skipped, .fail])
        XCTAssertNil(report.hops[0].detail)
        XCTAssertEqual(report.hops[1].fixes, [DoctorFix(action: "bootstrap", label: "Bootstrap", confirm: true)])
    }

    func testEveryContractActionIsKnown() {
        let contract = ["connect", "start_vm", "generate_aliases", "fetch_kubeconfig", "rescan_endpoints",
                        "sync_hosts", "approve_dns", "bootstrap", "open_local_network_settings"]
        XCTAssertEqual(DoctorAction.allCases.map(\.rawValue), contract)
    }

    // MARK: progress

    private func event(_ seq: Int, ts: Int64 = 100, step: ProgressStep = .ssh, state: ProgressState = .running) -> ProgressEvent {
        ProgressEvent(seq: seq, tsMs: ts, step: step, state: state, message: "m\(seq)")
    }

    func testLogAppendsAndResetsWhenNextGoesBack() {
        var log = ProgressLog()
        XCTAssertFalse(log.apply(ConnectProgress(events: [event(0), event(1)], next: 2, active: true)))
        XCTAssertFalse(log.apply(ConnectProgress(events: [event(2)], next: 3, active: true)))
        XCTAssertEqual(log.events.map(\.seq), [0, 1, 2])
        XCTAssertTrue(log.apply(ConnectProgress(events: [], next: 1, active: true)))
        XCTAssertEqual(log.since, 0)
        XCTAssertTrue(log.events.isEmpty)
    }

    func testLogIgnoresThePreviousOperationsEvents() {
        var log = ProgressLog()
        log.notBeforeMs = 50
        log.apply(ConnectProgress(events: [event(0, ts: 10), event(1, ts: 11)], next: 2, active: false))
        XCTAssertEqual(log.since, 0)
        XCTAssertTrue(log.events.isEmpty)
        // The new log already holds more events than the old one did: nothing of it may be skipped.
        XCTAssertEqual(log.since, 0)
        log.apply(ConnectProgress(events: [event(0, ts: 60), event(1, ts: 61), event(2, ts: 62)], next: 3, active: true))
        XCTAssertEqual(log.events.map(\.seq), [0, 1, 2])
    }

    func testDoctorKubeconfigFetchBlocksConnect() async throws {
        let mock = MockBackend()
        mock.setHandler { cmd, _ in
            if cmd == "fetch_kubeconfig" { Thread.sleep(forTimeInterval: 0.2) }
            return nil
        }
        let (s, _) = make(mock, profile())
        let run = Task { await s.requestFix(DoctorFix(action: "fetch_kubeconfig", label: "Fetch", confirm: false)) }
        while !commands(mock).contains("fetch_kubeconfig") { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(s.busy)
        await s.connect()
        XCTAssertFalse(commands(mock).contains("connect_profile"))
        await run.value
        XCTAssertFalse(s.busy)
    }

    func testConnectPollsUntilDoneThenStops() async throws {
        let mock = MockBackend()
        let ts = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        let json = connectJSON
        mock.setHandler { cmd, args in
            if cmd == "connect_profile" { Thread.sleep(forTimeInterval: 0.2); return .success(json) }
            guard cmd == "get_connect_progress" else { return nil }
            if args.contains("\"since\":0") {
                return .success(#"{"events":[{"seq":0,"ts_ms":\#(ts),"step":"ssh","state":"ok","message":"SSH ok"}],"next":1,"active":true}"#)
            }
            return .success(#"{"events":[],"next":1,"active":true}"#)
        }
        let (s, _) = make(mock, profile())
        await s.connect()
        XCTAssertEqual(s.progress.map(\.message), ["SSH ok"])
        let polls = commands(mock).filter { $0 == "get_connect_progress" }.count
        XCTAssertGreaterThan(polls, 1)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(commands(mock).filter { $0 == "get_connect_progress" }.count, polls)
    }

    func testRailShowsTheRunningStepFromEvents() {
        let steps = Rail.derive(profile: profile(), lastResult: nil, status: nil, activity: .connecting,
                                progress: [event(0, state: .ok), event(1, step: .kubeconfig)])
        XCTAssertEqual(steps.map(\.state), [.ok, .skipped, .ok, .running, .idle])
    }

    func testAdminPasswordHintOnlyWhileNameResolutionRuns() {
        func hint(_ mapping: HostMapping, _ current: ProgressEvent?) -> String {
            ConnectProgressLine.adminPromptHint(profile: profile(mapping: mapping), current: current)
        }
        for mapping in [HostMapping.hosts, .localDns] {
            XCTAssertTrue(hint(mapping, event(0, step: .dns)).contains("administrator password"))
            XCTAssertEqual(hint(mapping, nil), "")
            for step in [ProgressStep.resolve, .ssh, .kubeconfig, .verify] {
                XCTAssertEqual(hint(mapping, event(0, step: step)), "", step.rawValue)
            }
            XCTAssertEqual(hint(mapping, event(0, step: .dns, state: .ok)), "")
        }
        XCTAssertEqual(hint(.off, event(0, step: .dns)), "")
    }

    // MARK: doctor fixes

    private func fix(_ action: DoctorAction, confirm: Bool = false) -> DoctorFix {
        DoctorFix(action: action.rawValue, label: action.rawValue, confirm: confirm)
    }

    func testGatedFixesWaitForConfirmationEvenIfTheReportDoesNotAsk() async {
        let runtime = LocalRuntimeSource(provider: .colima, instance: "dev")
        for (action, command) in [(DoctorAction.startVm, "start_local_runtime"), (.syncHosts, "sync_hosts_file_cmd"),
                                  (.connect, "connect_profile")] {
            let mock = MockBackend()
            mock.stub(command, json: #"{"success":true,"message":""}"#)
            mock.stub("diagnose_profile", json: reportJSON)
            let (s, _) = make(mock, profile(mapping: .localDns, runtime: runtime))
            s.doctorPresented = true
            await s.requestFix(fix(action))
            XCTAssertEqual(s.pendingFix?.action, action)
            XCTAssertFalse(commands(mock).contains(command))
            await s.confirmPendingFix()
            XCTAssertTrue(commands(mock).contains(command), action.rawValue)
            XCTAssertEqual(commands(mock).last, "diagnose_profile")
        }
    }

    func testUngatedFixesRunAtOnceAndRediagnose() async {
        for (action, command) in [(DoctorAction.generateAliases, "generate_aliases"), (.fetchKubeconfig, "fetch_kubeconfig"),
                                  (.rescanEndpoints, "discover_cluster_endpoints_cmd"), (.connect, "connect_profile")] {
            let mock = MockBackend()
            mock.stub("diagnose_profile", json: reportJSON)
            let (s, _) = make(mock, profile())
            s.doctorPresented = true
            await s.requestFix(fix(action))
            XCTAssertNil(s.pendingFix)
            XCTAssertTrue(commands(mock).contains(command), action.rawValue)
            XCTAssertEqual(commands(mock).last, "diagnose_profile")
        }
    }

    func testReportCanAskForConfirmationOnAnyAction() async {
        let mock = MockBackend()
        let (s, _) = make(mock, profile())
        await s.requestFix(fix(.generateAliases, confirm: true))
        XCTAssertNotNil(s.pendingFix)
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testBootstrapAndPasswordFixesGoToThePrompt() async {
        for (p, action) in [(profile(bootstrap: true), DoctorAction.bootstrap), (profile(auth: .password), .connect),
                            (profile(auth: .password), .fetchKubeconfig)] {
            let mock = MockBackend()
            let (s, _) = make(mock, p)
            s.doctorPresented = true
            await s.requestFix(fix(action))
            if s.pendingFix != nil { await s.confirmPendingFix() }
            XCTAssertTrue(s.wantsPasswordFocus, action.rawValue)
            XCTAssertFalse(s.doctorPresented)
            XCTAssertTrue(mock.calls.isEmpty)
        }
    }

    func testBlockedFixesExplainAndDoNothing() async {
        for (p, action) in [(profile(), DoctorAction.startVm), (profile(), .bootstrap)] {
            let mock = MockBackend()
            let (s, _) = make(mock, p)
            await s.requestFix(fix(action))
            XCTAssertNotNil(s.doctorError)
            XCTAssertNil(s.pendingFix)
            XCTAssertTrue(mock.calls.isEmpty)
        }
    }

    func testVagrantStartConfirmsThenRunsWithTheProjectDirectory() async throws {
        let dir = "/Users/demo/lab"
        let vagrant = profile(runtime: LocalRuntimeSource(provider: .vagrant, instance: dir))
        let mock = MockBackend()
        mock.stub("start_local_runtime", json: #"{"success":true,"message":""}"#)
        let (s, _) = make(mock, vagrant)
        await s.requestFix(fix(.startVm))
        XCTAssertTrue(mock.calls.isEmpty)
        let message = try XCTUnwrap(s.pendingFix?.message)
        for part in ["vagrant up", "minutes", dir] { XCTAssertTrue(message.contains(part), part) }
        await s.confirmPendingFix()
        let call = try XCTUnwrap(mock.calls.first { $0.command == "start_local_runtime" })
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(call.argsJson.utf8)) as? [String: String])
        XCTAssertEqual(args, ["provider": "vagrant", "instance_name": dir])
        XCTAssertNil(s.doctorError)
        XCTAssertEqual(NextAction.forFailure(["VM is not running"], profile: vagrant, retry: .retryConnect),
                       [.retryConnect, .diagnose, .startVm])
    }

    func testLocalNetworkFixOpensSettingsWithoutCoreCall() async {
        let mock = MockBackend()
        let (s, _) = make(mock, profile())
        var opened: [URL] = []
        s.openSystemURL = { opened.append($0) }
        await s.requestFix(fix(.openLocalNetworkSettings))
        XCTAssertEqual(opened.map(\.absoluteString), ["x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"])
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testRediagnoseAfterFixWinsOverAnEarlierRunStillInFlight() async throws {
        let mock = MockBackend()
        let order = CallCounter()
        let slow = #"{"profile_id":"lab","generated_at":"old","hops":[]}"#
        let fast = #"{"profile_id":"lab","generated_at":"new","hops":[]}"#
        mock.setHandler { cmd, _ in
            guard cmd == "diagnose_profile" else { return nil }
            guard order.next() == 1 else { return .success(fast) }
            Thread.sleep(forTimeInterval: 0.3)
            return .success(slow)
        }
        let (s, _) = make(mock, profile())
        let first = Task { await s.diagnose() }
        while mock.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await s.diagnose()
        await first.value
        XCTAssertEqual(s.doctorReport?.generatedAt, "new")
        XCTAssertFalse(s.diagnosing)
    }

    func testApproveDnsOnlyNavigatesToTheEndpointsTab() async {
        for confirm in [false, true] {
            let mock = MockBackend()
            let (s, _) = make(mock, profile(mapping: .localDns))
            s.doctorPresented = true
            await s.requestFix(fix(.approveDns, confirm: confirm))
            XCTAssertFalse(s.doctorPresented)
            XCTAssertEqual(s.tab, "endpoints")
            XCTAssertNil(s.pendingFix)
            XCTAssertTrue(mock.calls.isEmpty)
        }
    }

    func testDismissingDuringAFixLeavesNothingStagedAndSkipsRediagnose() async throws {
        let mock = MockBackend()
        mock.setHandler { cmd, _ in
            if cmd == "generate_aliases" { Thread.sleep(forTimeInterval: 0.2) }
            return nil
        }
        let (s, _) = make(mock, profile())
        s.doctorPresented = true
        let run = Task { await s.requestFix(fix(.generateAliases)) }
        while !commands(mock).contains("generate_aliases") { try await Task.sleep(for: .milliseconds(5)) }
        s.closeDoctor()
        await run.value
        XCTAssertNil(s.pendingFix)
        XCTAssertFalse(commands(mock).contains("diagnose_profile"))
    }

    func testReopeningTheDoctorDropsAStagedFix() async {
        let mock = MockBackend()
        let (s, _) = make(mock, profile(mapping: .hosts))
        await s.requestFix(fix(.connect))
        XCTAssertNotNil(s.pendingFix)
        await s.openDoctor()
        XCTAssertNil(s.pendingFix)
    }

    func testSyncHostsFailureShowsInTheDoctor() async {
        let mock = MockBackend()
        mock.stubError("sync_hosts_file_cmd", message: "denied")
        mock.stub("diagnose_profile", json: reportJSON)
        let (s, _) = make(mock, profile(mapping: .hosts))
        s.doctorPresented = true
        await s.requestFix(fix(.syncHosts))
        await s.confirmPendingFix()
        XCTAssertTrue(s.doctorPresented)
        XCTAssertEqual(s.doctorError?.contains("denied"), true)
    }

    func testNoDiagnoseWhileTheSessionIsBusy() async {
        let mock = MockBackend()
        let (s, _) = make(mock, profile(runtime: LocalRuntimeSource(provider: .colima, instance: "dev")))
        s.testing = true
        await s.openDoctor()
        await s.diagnose()
        XCTAssertTrue(mock.calls.isEmpty)
        XCTAssertFalse(s.diagnosing)
    }

    func testBannerActionsAreBlockedWhileBusy() async {
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: MockBackend()))
        let session = store.session(for: profile())
        XCTAssertFalse(store.isBlocked(.startVm, profileId: "lab"))
        session.connecting = true
        XCTAssertTrue(store.isBlocked(.startVm, profileId: "lab"))
        XCTAssertTrue(store.isBlocked(.diagnose, profileId: "lab"))
        XCTAssertFalse(store.isBlocked(.bootstrap, profileId: "lab"))
    }

    // MARK: next actions

    func testNextActionsAreConservative() {
        let colima = profile(runtime: LocalRuntimeSource(provider: .colima, instance: "dev"))
        XCTAssertEqual(NextAction.forFailure(["connection refused"], profile: colima, retry: .retryConnect), [.retryConnect, .diagnose])
        XCTAssertEqual(NextAction.forFailure(["colima is not running"], profile: colima, retry: .retryConnect), [.retryConnect, .diagnose, .startVm])
        XCTAssertEqual(NextAction.forFailure(["VM is not running"], profile: profile(), retry: .retryTest), [.retryTest, .diagnose])
        XCTAssertEqual(NextAction.forFailure(["Permission denied (publickey)"], profile: profile(bootstrap: true), retry: .retryConnect),
                       [.retryConnect, .diagnose, .bootstrap])
    }

    func testConnectFailureBannerCarriesActions() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "boom")
        let (s, banner) = make(mock, profile())
        await s.connect()
        XCTAssertEqual(banner.statusMessage?.nextActions, [.retryConnect, .diagnose])
        XCTAssertEqual(banner.statusMessage?.profileId, "lab")
    }

    // MARK: stale target

    func testResultForAnEditedTargetIsDiscarded() async throws {
        for (command, json) in [("connect_profile", connectJSON),
                                ("probe_profile_hosts", #"[{"host":"cp1","reachable":false,"detail":"x"}]"#)] {
            let mock = MockBackend()
            mock.setHandler { cmd, _ in
                guard cmd == command else { return nil }
                Thread.sleep(forTimeInterval: 0.2)
                return .success(json)
            }
            var p = profile()
            let (s, banner) = make(mock, p)
            let run = Task { if command == "connect_profile" { await s.connect() } else { await s.testConnection() } }
            while !commands(mock).contains(command) { try await Task.sleep(for: .milliseconds(5)) }
            p.hosts[0].address = "192.0.2.99"
            s.setProfile(p)
            await run.value
            XCTAssertNil(s.lastResult, command)
            XCTAssertNil(s.connectOutcome, command)
            XCTAssertEqual(banner.statusMessage?.title, "Lab: result discarded")
        }
    }

    func testRetargetIgnoresPersistedStatusUntilReconnect() async {
        let mock = MockBackend()
        mock.stub("get_profile_status", json: #"{"ssh":true,"kubeconfig":true,"kubernetes":true}"#)
        mock.stub("connect_profile", json: connectJSON)
        var p = profile()
        let (s, _) = make(mock, p)
        await s.refreshStatus()
        p.hosts[0].address = "192.0.2.99"
        s.setProfile(p)
        await s.refreshStatus()
        XCTAssertNil(s.status)
        await s.connect()
        XCTAssertNotNil(s.status)
    }

    // MARK: badges

    func testNavBadgeReflectsSessionHealth() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "boom")
        let store = ClusterSessionsStore(api: ClusterDeckAPI(backend: mock))
        let p = profile()
        let badges = { MainWindow.badges(OverviewModel().attention(profiles: [p], inventory: nil, sessions: store)) }
        XCTAssertNil(badges()[.clusters])
        await store.connect(p)
        XCTAssertEqual(badges()[.clusters], 1)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
