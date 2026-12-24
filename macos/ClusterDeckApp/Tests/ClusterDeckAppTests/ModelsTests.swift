import XCTest
@testable import ClusterDeckApp

/// Fixtures use only example.invalid / 192.0.2.x / 10.0.0.x placeholders.
final class ModelsTests: XCTestCase {
    func testVerificationResultDecodesWithAndWithoutRecreateNotice() throws {
        let base = #""ssh":true,"kubeconfig":true,"kubernetes":true"#
        XCTAssertNil(try ClusterDeckJSON.decode(VerificationResult.self, from: "{\(base)}").recreated)
        let json = "{\(base),\"recreated\":{\"detected_at\":\"2026-12-24T00:00:00Z\",\"healed\":[\"Endpoint cp1 moved a→b\"]}}"
        let value = try ClusterDeckJSON.decode(VerificationResult.self, from: json)
        XCTAssertEqual(value.recreated, RecreateNotice(detectedAt: "2026-12-24T00:00:00Z", healed: ["Endpoint cp1 moved a→b"]))
        XCTAssertEqual(try ClusterDeckJSON.decode(VerificationResult.self, from: try ClusterDeckJSON.encodeToString(value)), value)
    }

    @MainActor func testRecreateSummaryNamesOnlyWhatWasHealed() {
        XCTAssertEqual(RecreateNoticeBanner.summary(name: "lab", healed: ["SSH host key for cp1 changed — re-trusted", "Kubeconfig refreshed (new cluster CA)"]),
                       "Looks like lab was recreated — ClusterDeck re-trusted the host key, refreshed kubeconfig.")
    }

    private func roundTrip<T: Codable & Equatable>(_ json: String, as type: T.Type, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let value = try ClusterDeckJSON.decode(T.self, from: json)
        let again = try ClusterDeckJSON.decode(T.self, from: try ClusterDeckJSON.encodeToString(value))
        XCTAssertEqual(value, again, file: file, line: line)
        return value
    }

    func testProfileFullAndMinimal() throws {
        let full = #"""
        {"id":"demo-1","name":"Demo","hosts":[{"name":"cp1","address":"192.0.2.10","port":22,"user":"ops","identity_file":null,"auth":"key"},
        {"name":"w1","address":"10.0.0.5","port":2222,"user":"ops","identity_file":"~/.ssh/id_ed25519","auth":"password"}],
        "bastion":{"name":"jump","address":"jump.example.invalid","port":22,"user":"ops","identity_file":null},
        "bootstrap":{"enabled":true,"retries":3,"retry_delay_secs":5},
        "kubeconfig":{"remote_path":"/etc/k8s/admin.conf","control_plane":"cp1","local_path":"/tmp/x.yaml","context":"demo"},
        "host_mapping":"local_dns","approved_dns_zones":["demo.example.invalid"],"gateway_address":"192.0.2.99",
        "sso_username_template":"p-{key}","trusted_cas":[{"secret_ref":"ns/ca","fingerprint_sha256":"AA:BB","fingerprint_sha1":"CC","subject_cn":"Demo CA","not_after":"2030-01-01T00:00:00Z","trusted_at":"2026-01-01T00:00:00Z"}],
        "local_runtime":{"provider":"colima","instance":"default"}}
        """#
        let p = try roundTrip(full, as: Profile.self)
        XCTAssertEqual(p.hostMapping, .localDns)
        XCTAssertEqual(p.hosts[1].auth, .password)
        XCTAssertEqual(p.bootstrap.retryDelaySecs, 5)
        XCTAssertEqual(p.trustedCas[0].fingerprintSha256, "AA:BB")
        XCTAssertEqual(p.localRuntime?.provider, .colima)

        let minimal = #"{"id":"a","name":"A","hosts":[],"bastion":null,"bootstrap":{"enabled":false,"retries":1,"retry_delay_secs":1},"kubeconfig":null,"host_mapping":"off","trusted_cas":[]}"#
        let m = try roundTrip(minimal, as: Profile.self)
        XCTAssertEqual(m.approvedDnsZones, [])
        XCTAssertNil(m.gatewayAddress)
    }

    func testVagrantSourceRoundTrips() throws {
        let source = try roundTrip(#"{"provider":"vagrant","instance":"/proj/lab"}"#, as: LocalRuntimeSource.self)
        XCTAssertEqual(source.provider, .vagrant)
    }

    func testProfileEncodesSnakeCaseKeysAndEnumRawValues() throws {
        var p = Profile(id: "a", name: "A")
        p.hostMapping = .localDns
        p.trustedCas = [TrustedCa(secretRef: "n/s", fingerprintSha256: "x", fingerprintSha1: "y", subjectCn: "c", notAfter: "n", trustedAt: "t")]
        let json = try ClusterDeckJSON.encodeToString(p)
        XCTAssertTrue(json.contains("\"host_mapping\":\"local_dns\""), json)
        XCTAssertTrue(json.contains("\"retry_delay_secs\""), json)
        XCTAssertTrue(json.contains("\"fingerprint_sha256\""), json)
        XCTAssertTrue(json.contains("\"fingerprint_sha1\""), json)
        XCTAssertTrue(json.contains("\"subject_cn\""), json)
        XCTAssertFalse(json.contains("hostMapping"))
    }

    func testDictionaryKeysAreNotCaseConverted() throws {
        let z = try roundTrip(#"{"zones":["a.example.invalid"],"by_host":{"my_host.a.example.invalid":["a.example.invalid"],"web_Node":["x"]}}"#, as: SuggestedDnsZones.self)
        XCTAssertEqual(Set(z.byHost.keys), ["my_host.a.example.invalid", "web_Node"])
        let json = try ClusterDeckJSON.encodeToString(z)
        XCTAssertTrue(json.contains("\"my_host.a.example.invalid\""))
        XCTAssertTrue(json.contains("\"web_Node\""))
        XCTAssertTrue(json.contains("\"by_host\""))

        let v = try roundTrip(#"{"conflicts":[],"skipped_hosts":[],"prompted":false,"cancelled":false,"zone_records":{"lab_one.example.invalid":3}}"#, as: DnsApplyView.self)
        XCTAssertEqual(v.zoneRecords?["lab_one.example.invalid"], 3)
    }

    func testSnakeCaseEnumRawValues() throws {
        let c = try roundTrip(#"{"zone":"z.example.invalid","kind":"owned_by_other_profile","profile_ids":["a","b"]}"#, as: DnsConflict.self)
        XCTAssertEqual(c.kind, .ownedByOtherProfile)
        let s = try roundTrip(#"{"profile_id":"a","host":"h","reason":"r","reason_kind":"invalid_ipv4","suggested_zones":[]}"#, as: DnsSkippedHost.self)
        XCTAssertEqual(s.reasonKind, .invalidIpv4)
        for k in ["unowned", "owned_by_other_profile", "invalid_zone", "unreadable", "claimed_by_multiple"] {
            XCTAssertNotNil(DnsConflictKind(rawValue: k))
        }
        for k in ["outside_zones", "covered_by_other_profile", "invalid_dns_name", "invalid_ipv4"] {
            XCTAssertNotNil(SkippedReasonKind(rawValue: k))
        }
        for k in ["forbidden_caller", "forbidden", "not_found", "backend_mismatch", "unsupported_service", "impersonation_refused", "timeout", "kubectl_failed"] {
            XCTAssertNotNil(LoginErrorCode(rawValue: k))
        }
    }

    func testConnectionResultAndSyncHosts() throws {
        let r = try roundTrip(#"""
        {"hosts":[{"host":"cp1","reachable":true,"detail":"ok"}],"aliases_written":true,
        "kubeconfig":{"cluster_name":"c","context_name":"c","local_path":"/tmp/k"},
        "verification":{"ssh":true,"kubeconfig":true,"kubernetes":true,"node_count":3,"kubernetes_version":"v1.30.0","api_endpoint":"https://192.0.2.10:6443","last_verified":"2026-01-01T00:00:00Z"},
        "endpoints":[{"host":"app.example.invalid","ip":"192.0.2.20","source":"ingress","resource_name":"app","sso_oidc":true}],"errors":[]}
        """#, as: ConnectionResult.self)
        XCTAssertEqual(r.verification.nodeCount, 3)
        XCTAssertEqual(r.endpoints[0].ssoOidc, true)
        XCTAssertEqual(r.endpoints[0].resolvedId, "ingress:app:app.example.invalid")

        let sync = try roundTrip(#"""
        {"success":true,"endpoints_count":1,"hosts_count":1,"endpoints":[],"message":"m","warning":null,
        "conflicts":[{"hostname":"a.example.invalid","our_ip":"10.0.0.1","other_ip":"10.0.0.2","other_owner":null,"we_win":false}]}
        """#, as: SyncHostsResult.self)
        XCTAssertNil(sync.dnsConflicts)
        XCTAssertEqual(sync.conflicts[0].weWin, false)
    }

    func testInventory() throws {
        let inv = try roundTrip(#"""
        {"mode":"live","timestamp":"2026-01-01T00:00:00Z","host":{"platform":"macos","architecture":"arm64","cpu":10,"memory_gib":32.0},
        "machines":[{"id":"m1","runtime_id":null,"name":"vm1","runtime":"Colima","orchestrator":null,"environment":"dev","state":"running","cpu":2,"memory_gib":4.5,"disk_gib":60,"disk_used_gib":null,"created_at":1767225600000,"ips":["192.0.2.5"],"kubernetes":"v1.30","delete_kind":"destroy"}],
        "providers":[{"id":"colima","label":"Colima","status":"available","message":null}],
        "summary":{"running":1,"cpu":2,"memory_gib":4.5,"disk_gib":60,"unknown_resources":0,"warnings":[]}}
        """#, as: Inventory.self)
        XCTAssertEqual(inv.machines[0].deleteKind, .destroy)
        XCTAssertEqual(inv.machines[0].createdAt, 1_767_225_600_000)
        XCTAssertEqual(inv.host.memoryGib, 32.0)
    }

    func testDeletePlanRoundTripKeepsWireShape() throws {
        let plan = try roundTrip(#"""
        {"targets":[{"provider":"vagrant","name":"n","project_dir":"/tmp/p","vagrant_id":"abc","machine_identity":"i:p:q","delete_kind":"prune"}],
        "stale_entries":[{"vagrant_id":"abc","machine_name":"n","project_dir":"/tmp/p"}]}
        """#, as: DeletePlan.self)
        let json = try ClusterDeckJSON.encodeToString(plan)
        for key in ["project_dir", "vagrant_id", "machine_identity", "delete_kind", "stale_entries", "machine_name"] {
            XCTAssertTrue(json.contains("\"\(key)\""), key)
        }
    }

    func testKubeconfigAndLocalDnsAndSettings() throws {
        _ = try roundTrip(#"{"path":"/tmp/c","exists":true,"size_bytes":10,"current_context":null,"contexts":[{"name":"a","cluster":"c","user":"u","server":"https://192.0.2.1:6443","is_current":true}],"raw_yaml":null}"#, as: UserKubeconfigDetails.self)
        _ = try roundTrip(#"{"agent_loaded":true,"pid":123,"generation":2,"loaded_generation":null,"last_error":null,"port":5353,"zones":[{"zone":"z","owner":"o","records":1}]}"#, as: LocalDnsStatus.self)
        let s = try roundTrip(#"{"browser":null,"terminal":"com.example.term"}"#, as: AppSettings.self)
        XCTAssertNil(s.browser)
        // Both keys are always sent so clearing a choice persists.
        let json = try ClusterDeckJSON.encodeToString(AppSettings())
        XCTAssertEqual(json, #"{"browser":null,"terminal":null}"#)
        _ = try roundTrip(#"{"browsers":[{"bundle_id":"com.example.b","name":"B","path":"/Applications/B.app"}],"terminals":[]}"#, as: InstalledApps.self)
    }

    func testDiscoveredLocalHost() throws {
        let h = try roundTrip(#"""
        {"provider":"Colima","instance_name":"default","status":"Running","host_name":"colima","address":"127.0.0.1","port":50022,"user":"ops","identity_file":null,
        "runtime":"docker","kube_context":null,"kube_remote_path":null,"arch":"aarch64","cpus":2,"memory_bytes":4294967296,"disk_bytes":64424509440,"docker_context":null}
        """#, as: DiscoveredLocalHost.self)
        XCTAssertEqual(h.memoryBytes, 4_294_967_296)
        XCTAssertNil(h.volatileForward)
    }

    func testUpdateResult() throws {
        XCTAssertEqual(try ClusterDeckJSON.decode(UpdateResult.self, from: #"{"status":"up_to_date","current":"0.9.2"}"#), .upToDate(current: "0.9.2"))
        XCTAssertEqual(try ClusterDeckJSON.decode(UpdateResult.self, from: #"{"status":"available","version":"0.9.3","url":"https://example.invalid/r"}"#), .available(version: "0.9.3", url: "https://example.invalid/r"))
        XCTAssertEqual(try ClusterDeckJSON.decode(UpdateResult.self, from: #"{"status":"failed","reason":"offline"}"#), .failed(reason: "offline"))
        let again = try ClusterDeckJSON.decode(UpdateResult.self, from: try ClusterDeckJSON.encodeToString(UpdateResult.available(version: "1", url: "u")))
        XCTAssertEqual(again, .available(version: "1", url: "u"))
    }

    func testLoginAccountDescriptionRedactsPassword() {
        let a = LoginAccount(label: "l", key: nil, username: "u", password: "s3cret-value")
        XCTAssertFalse("\(a)".contains("s3cret-value"))
        XCTAssertFalse(String(reflecting: a).contains("s3cret-value"))
    }
}
