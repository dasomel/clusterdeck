import XCTest
@testable import ClusterDeckApp

@MainActor
final class ClustersSessionTests: XCTestCase {
    private func profile(auth: AuthMode = .key, bootstrap: Bool = false, mapping: HostMapping = .off, kube: Bool = true) -> Profile {
        Profile(id: "lab", name: "Lab",
                hosts: [Host(name: "cp1", address: "192.0.2.10", user: "ops", auth: auth)],
                bootstrap: BootstrapPolicy(enabled: bootstrap),
                kubeconfig: kube ? KubeconfigSource(remotePath: "/etc/k.yaml", controlPlane: "cp1", localPath: "/tmp/lab.yaml", context: "lab") : nil,
                hostMapping: mapping)
    }

    private let verification = #"{"ssh":true,"kubeconfig":true,"kubernetes":true,"node_count":1,"kubernetes_version":"v1.30.0","api_endpoint":"https://192.0.2.10:6443","last_verified":null}"#

    private func connectionJSON(reachable: Bool = true, endpoints: String = "[]") -> String {
        #"{"hosts":[{"host":"cp1","reachable":\#(reachable),"detail":"\#(reachable ? "" : "refused")"}],"aliases_written":true,"kubeconfig":null,"verification":\#(verification),"endpoints":\#(endpoints),"errors":[]}"#
    }

    private func make(_ mock: MockBackend, profile p: Profile) -> (ClusterSession, StatusStore) {
        let banner = StatusStore()
        let api = ClusterDeckAPI(backend: mock)
        let s = ClusterSession(api: api, banner: banner, profiles: ProfilesStore(api: api))
        s.setProfile(p)
        return (s, banner)
    }

    func testNeedsSshPasswordFollowsHostAuth() {
        let (key, _) = make(MockBackend(), profile: profile(auth: .key))
        let (pw, _) = make(MockBackend(), profile: profile(auth: .password))
        XCTAssertFalse(key.needsSshPassword)
        XCTAssertTrue(pw.needsSshPassword)
    }

    func testConnectSuccessSendsPasswordsClearsThemAndPushesBanner() async throws {
        let mock = MockBackend()
        mock.stub("connect_profile", json: connectionJSON())
        mock.stub("discover_cluster_cas_cmd", json: "[]")
        mock.stub("get_hosts_file_status", json: #"{"managed_by_profile":false,"is_synced":true,"active_entries":[],"pending_entries":[],"conflicts":[]}"#)
        mock.stub("get_profile_status", json: verification)
        let (s, banner) = make(mock, profile: profile(auth: .password, bootstrap: true))
        s.sshPassword = "ssh-secret"; s.bootstrapPassword = "boot-secret"
        await s.connect()
        let call = try XCTUnwrap(mock.calls.first { $0.command == "connect_profile" })
        XCTAssertTrue(call.argsJson.contains("boot-secret") && call.argsJson.contains("ssh-secret"))
        XCTAssertEqual(s.sshPassword, ""); XCTAssertEqual(s.bootstrapPassword, "")
        XCTAssertFalse(s.connecting); XCTAssertFalse(s.busy)
        XCTAssertEqual(s.lastResult?.hosts.count, 1)
        XCTAssertEqual(s.status?.kubernetesVersion, "v1.30.0")
        XCTAssertEqual(s.hostsStatus?.isSynced, true)
        XCTAssertEqual(banner.statusMessage?.type, .success)
        XCTAssertEqual(banner.statusMessage?.title, "Connect & Sync completed successfully")
    }

    func testConnectOmitsEmptyPasswords() async throws {
        let mock = MockBackend()
        mock.stub("connect_profile", json: connectionJSON())
        let (s, _) = make(mock, profile: profile())
        await s.connect()
        let call = try XCTUnwrap(mock.calls.first { $0.command == "connect_profile" })
        XCTAssertFalse(call.argsJson.contains("password"))
    }

    func testConnectFailureReportsErrorAndStillClearsPasswords() async {
        let mock = MockBackend()
        mock.stubError("connect_profile", message: "ssh exploded")
        let (s, banner) = make(mock, profile: profile(auth: .password))
        s.sshPassword = "pw"
        await s.connect()
        XCTAssertEqual(s.sshPassword, "")
        XCTAssertFalse(s.connecting)
        XCTAssertNil(s.lastResult)
        XCTAssertEqual(banner.statusMessage?.type, .error)
        XCTAssertEqual(banner.statusMessage?.title, "Connect & Sync error")
        XCTAssertEqual(banner.statusMessage?.details, ["ssh exploded"])
    }

    func testConnectWithUnreachableHostWarnsAndCaFailureEmptiesViews() async {
        let mock = MockBackend()
        mock.stub("connect_profile", json: connectionJSON(reachable: false))
        mock.stubError("discover_cluster_cas_cmd", message: "nope")
        let (s, banner) = make(mock, profile: profile())
        s.caViews = []
        await s.connect()
        XCTAssertEqual(banner.statusMessage?.type, .warning)
        XCTAssertTrue(s.caViews.isEmpty)
    }

    func testBusyFlagDuringConnectAndNoReentry() async {
        let mock = MockBackend()
        mock.stub("connect_profile", json: connectionJSON())
        let (s, _) = make(mock, profile: profile())
        s.testing = true
        await s.connect() // busy -> ignored
        XCTAssertTrue(mock.calls.isEmpty)
        XCTAssertTrue(s.busy)
    }

    func testTestConnectionKeepsEarlierVerificationAndClearsSshPassword() async throws {
        let mock = MockBackend()
        mock.stub("probe_profile_hosts", json: #"[{"host":"cp1","reachable":false,"detail":"timeout"}]"#)
        let (s, banner) = make(mock, profile: profile(auth: .password))
        s.lastResult = SessionResult(aliasesWritten: true, verification: try ClusterDeckJSON.decode(VerificationResult.self, from: verification))
        s.sshPassword = "pw"
        await s.testConnection()
        XCTAssertEqual(s.sshPassword, "")
        XCTAssertFalse(s.testing)
        XCTAssertEqual(s.lastResult?.hosts.first?.reachable, false)
        XCTAssertEqual(s.lastResult?.aliasesWritten, true)
        XCTAssertNotNil(s.lastResult?.verification)
        XCTAssertEqual(banner.statusMessage?.type, .warning)
        let call = try XCTUnwrap(mock.calls.first)
        XCTAssertTrue(call.argsJson.contains("\"password\":\"pw\""))
    }

    func testTestConnectionWithoutPriorResultLeavesVerificationNil() async {
        let mock = MockBackend()
        mock.stub("probe_profile_hosts", json: #"[{"host":"cp1","reachable":true,"detail":""}]"#)
        let (s, banner) = make(mock, profile: profile())
        await s.testConnection()
        XCTAssertNil(s.lastResult?.verification)
        XCTAssertEqual(banner.statusMessage?.title, "Test Connection succeeded")
    }

    func testTestConnectionError() async {
        let mock = MockBackend()
        mock.stubError("probe_profile_hosts", message: "forbidden_caller")
        let (s, banner) = make(mock, profile: profile())
        await s.testConnection()
        XCTAssertEqual(banner.statusMessage?.title, "Test Connection error")
        XCTAssertEqual(banner.statusMessage?.details, ["This action is only available from the main ClusterDeck window."])
    }

    func testSetProfileDifferentIdResetsEphemeralState() {
        let (s, _) = make(MockBackend(), profile: profile())
        s.lastResult = SessionResult(); s.sshPassword = "x"; s.bootstrapPassword = "y"; s.caViews = []
        s.setProfile(profile())            // same id: keep
        XCTAssertNotNil(s.lastResult); XCTAssertEqual(s.sshPassword, "x")
        var other = profile(); other.id = "other"
        s.setProfile(other)
        XCTAssertNil(s.lastResult); XCTAssertEqual(s.sshPassword, ""); XCTAssertEqual(s.bootstrapPassword, "")
    }

    func testRefreshStatusFailureKeepsLastStatus() async {
        let mock = MockBackend()
        mock.stub("get_profile_status", json: verification)
        let (s, _) = make(mock, profile: profile())
        await s.refreshStatus()
        XCTAssertNotNil(s.status)
        mock.stubError("get_profile_status", message: "x")
        await s.refreshStatus()
        XCTAssertNotNil(s.status)
    }

    func testMergeKubeconfigCreatesResultAndReportsBackup() async {
        let mock = MockBackend()
        mock.stub("merge_kubeconfig_to_system", json: #"{"success":true,"target_path":"/t","context_name":"lab","clusters_count":1,"contexts_count":1,"backup":{"backed_up":true,"backup_path":"/b/config.bak","message":"ok"},"message":"merged"}"#)
        mock.stub("get_profile_status", json: verification)
        let (s, banner) = make(mock, profile: profile())
        await s.mergeKubeconfig()
        XCTAssertFalse(s.merging)
        XCTAssertEqual(s.lastResult?.verification?.kubernetes, true)
        XCTAssertEqual(s.lastResult?.hosts, []) // unprobed hosts stay unknown
        XCTAssertEqual(banner.statusMessage?.title, "Added to ~/.kube/config")
        XCTAssertEqual(banner.statusMessage?.details, ["merged", "Safety backup created: /b/config.bak"])
    }

    func testMergeKubeconfigFailure() async {
        let mock = MockBackend()
        mock.stubError("merge_kubeconfig_to_system", message: "denied")
        let (s, banner) = make(mock, profile: profile())
        await s.mergeKubeconfig()
        XCTAssertFalse(s.merging)
        XCTAssertEqual(banner.statusMessage?.type, .error)
    }

    func testDiscoverEndpointsStoresWarningAndSessionResult() async {
        let mock = MockBackend()
        mock.stub("discover_cluster_endpoints_cmd", json: #"{"endpoints":[{"host":"app.example.invalid","ip":"10.0.0.5","source":"ingress","resource_name":"web"}],"warning":"partial"}"#)
        mock.stub("discover_cluster_cas_cmd", json: "[]")
        let (s, banner) = make(mock, profile: profile())
        await s.discoverEndpoints()
        XCTAssertFalse(s.discoveringEndpoints)
        XCTAssertEqual(s.lastResult?.endpoints.count, 1)
        XCTAssertEqual(s.lastResult?.errors, ["partial"])
        XCTAssertEqual(s.scanWarning, "partial")
        XCTAssertEqual(banner.statusMessage?.type, .warning)
    }

    func testSyncHostsLocalDnsRecordsSkippedAndOpensConflictResolver() async {
        let mock = MockBackend()
        mock.stub("sync_hosts_file_cmd", json: #"{"success":true,"endpoints_count":1,"hosts_count":1,"endpoints":[],"message":"done","conflicts":[{"hostname":"a.example.invalid","our_ip":"10.0.0.1","other_ip":"10.0.0.2","other_owner":"rival","we_win":false}],"skipped_hosts":[{"profile_id":"lab","host":"a.example.invalid","reason":"r","reason_kind":"outside_zones","suggested_zones":["example.invalid"]}]}"#)
        mock.stub("get_hosts_file_status", json: #"{"managed_by_profile":true,"is_synced":true,"active_entries":[],"pending_entries":[],"conflicts":[]}"#)
        mock.stub("local_dns_status", json: #"{"agent_loaded":true,"generation":1,"port":5353,"zones":[]}"#)
        let (s, banner) = make(mock, profile: profile(mapping: .localDns))
        s.lastResult = SessionResult()
        await s.syncHosts()
        XCTAssertFalse(s.syncingHosts)
        XCTAssertEqual(s.dnsSkipped.count, 1)
        XCTAssertEqual(s.dnsStatus?.agentLoaded, true)
        XCTAssertEqual(s.conflictGroups?.owners.map(\.ownerId), ["rival"])
        XCTAssertEqual(banner.statusMessage?.title, "Local DNS Synced")
        XCTAssertTrue(banner.statusMessage?.details?.last?.contains("approve example.invalid") == true)
    }

    func testResolveConflictsRemovesOwnersAndClosesDialog() async {
        let mock = MockBackend()
        mock.stub("remove_hosts_file_cmd", json: #"{"success":true,"endpoints_count":0,"hosts_count":0,"endpoints":[],"message":"gone","conflicts":[]}"#)
        mock.stub("get_hosts_file_status", json: #"{"managed_by_profile":true,"is_synced":true,"active_entries":[],"pending_entries":[],"conflicts":[]}"#)
        let (s, banner) = make(mock, profile: profile())
        s.conflictGroups = ConflictGroups(owners: [ConflictOwner(ownerId: "rival", hosts: []), ConflictOwner(ownerId: "bad id!", hosts: []), ConflictOwner(ownerId: "lab", hosts: [])], unmanaged: [])
        await s.resolveConflicts()
        XCTAssertNil(s.conflictGroups)
        XCTAssertFalse(s.resolvingConflicts)
        let removals = mock.calls.filter { $0.command == "remove_hosts_file_cmd" }
        XCTAssertEqual(removals.count, 1) // current profile and unsafe ids are skipped
        XCTAssertTrue(removals[0].argsJson.contains("rival"))
        XCTAssertEqual(banner.statusMessage?.details, ["Removed ClusterDeck blocks for: rival"])
    }

    func testResolveConflictsStopsAtFirstFailure() async {
        let mock = MockBackend()
        mock.stubError("remove_hosts_file_cmd", message: "cancelled")
        mock.stub("get_hosts_file_status", json: "null")
        let (s, _) = make(mock, profile: profile())
        s.conflictGroups = ConflictGroups(owners: [ConflictOwner(ownerId: "a", hosts: []), ConflictOwner(ownerId: "b", hosts: [])], unmanaged: [])
        await s.resolveConflicts()
        XCTAssertEqual(s.resolveError, "cancelled")
        XCTAssertNotNil(s.conflictGroups)
        XCTAssertEqual(mock.calls.filter { $0.command == "remove_hosts_file_cmd" }.count, 1)
    }

    func testTrustRotatedCaUsesReplaceAndRefreshes() async {
        let mock = MockBackend()
        mock.stub("replace_ca_cmd", json: #"{"secret_ref":"ns/ca","fingerprint_sha256":"aa","fingerprint_sha1":"bb","subject_cn":"Lab CA","not_after":"2030","trusted_at":"now"}"#)
        mock.stub("discover_cluster_cas_cmd", json: #"[{"secret_ref":"ns/ca","source_hosts":["a"],"subject_cn":"Lab CA","not_after":"2030","fingerprint_sha256":"aa","status":"trusted","warnings":[]}]"#)
        let (s, banner) = make(mock, profile: profile())
        let ca = DiscoveredCaView(secretRef: "ns/ca", sourceHosts: ["a"], subjectCn: "Lab CA", notAfter: "2030", fingerprintSha256: "aa", status: .rotated, warnings: [])
        await s.trustCa(ca)
        XCTAssertTrue(mock.calls.contains { $0.command == "replace_ca_cmd" })
        XCTAssertFalse(mock.calls.contains { $0.command == "trust_ca_cmd" })
        XCTAssertFalse(s.caActionBusy)
        XCTAssertEqual(s.caViews.first?.status, .trusted)
        XCTAssertEqual(banner.statusMessage?.title, "CA Trust Updated")
    }

    func testRemoveCaFailureReportsError() async {
        let mock = MockBackend()
        mock.stubError("remove_ca_cmd", message: "keychain denied")
        let (s, banner) = make(mock, profile: profile())
        let ca = DiscoveredCaView(secretRef: "ns/ca", sourceHosts: [], subjectCn: "", notAfter: "", fingerprintSha256: "aa", status: .trusted, warnings: [])
        await s.removeCa(ca)
        XCTAssertFalse(s.caRemoveBusy)
        XCTAssertEqual(banner.statusMessage?.title, "CA Remove failed")
    }

    func testApproveZoneCancelledWarns() async {
        let mock = MockBackend()
        mock.stub("approve_dns_zone", json: #"{"conflicts":[],"skipped_hosts":[],"prompted":true,"cancelled":true}"#)
        mock.stub("local_dns_status", json: #"{"agent_loaded":false,"generation":0,"port":5353,"zones":[]}"#)
        let (s, banner) = make(mock, profile: profile(mapping: .localDns))
        await s.approveZone("example.invalid")
        XCTAssertNil(s.approvingZone)
        XCTAssertEqual(banner.statusMessage?.title, "Zone Approval Incomplete")
    }

    func testOpenSshSessionNoteBecomesWarning() async {
        let mock = MockBackend()
        mock.stub("open_ssh_session", json: #""Terminal not found""#)
        let (s, banner) = make(mock, profile: profile())
        await s.openSshSession("cp1")
        XCTAssertEqual(banner.statusMessage?.type, .warning)
        XCTAssertEqual(banner.statusMessage?.title, "Terminal not found")
    }

    func testDeleteBannerCopy() throws {
        XCTAssertEqual(ClustersDelete.success(view: nil, profileName: "Lab").title, "Profile \"Lab\" deleted")
        let cancelled = try ClusterDeckJSON.decode(DnsApplyView.self, from: #"{"conflicts":[],"skipped_hosts":[],"prompted":true,"cancelled":true}"#)
        XCTAssertEqual(ClustersDelete.success(view: cancelled, profileName: "Lab").type, .warning)
        let conflicted = try ClusterDeckJSON.decode(DnsApplyView.self, from: #"{"conflicts":[{"zone":"z.invalid","kind":"unowned","profile_ids":[]}],"skipped_hosts":[],"prompted":false,"cancelled":false}"#)
        XCTAssertEqual(ClustersDelete.success(view: conflicted, profileName: "Lab").details, ["Local DNS updated with conflicts: z.invalid"])
        XCTAssertEqual(ClustersDelete.failure(message: "local DNS cleanup failed").type, .warning)
        XCTAssertEqual(ClustersDelete.failure(message: "disk").type, .error)
    }
}
