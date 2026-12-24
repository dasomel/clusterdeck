import XCTest
@testable import ClusterDeckApp

final class SupportTests: XCTestCase {
    private func machine(_ id: String, name: String = "n", state: String = "running", ips: [String] = ["10.0.0.1"]) -> Machine {
        Machine(id: id, runtimeId: nil, name: name, runtime: "Colima", orchestrator: nil, environment: "dev", state: state,
                cpu: 2, memoryGib: 4, diskGib: 60, diskUsedGib: nil, createdAt: nil, ips: ips, kubernetes: "none", deleteKind: nil)
    }

    private func host(_ name: String) -> ClusterDeckApp.Host { ClusterDeckApp.Host(name: name, address: "192.0.2.1", user: "ops") }

    func testFormat() {
        XCTAssertEqual(Format.formatNum(4), "4")
        XCTAssertEqual(Format.formatNum(4.25), "4.3")
        XCTAssertEqual(Format.formatNum(nil), "—")
        XCTAssertEqual(Format.formatDisk(60, 12.5), "12.5 / 60 GiB")
        XCTAssertEqual(Format.formatDisk(nil, nil), "—")
        XCTAssertEqual(Format.count(1, "host"), "1 host")
        XCTAssertEqual(Format.count(2, "host"), "2 hosts")
        XCTAssertEqual(Format.formatBytes(2048), "2.0 KB")
        XCTAssertEqual(Format.gib(1_073_741_824), "1.0 GiB")
        XCTAssertEqual(Format.target(host("cp1")), "cp1 (192.0.2.1:22)")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter().string(from: now.addingTimeInterval(-7200))
        XCTAssertEqual(Format.relativeTime(iso, now: now), "2h ago")
        XCTAssertEqual(Format.relativeTime(nil), "—")
    }

    func testAttention() {
        let p1 = Profile(id: "a", name: "A")
        var p2 = Profile(id: "b", name: "B", hosts: [host("h")])
        p2.kubeconfig = KubeconfigSource(remotePath: "r", controlPlane: "h", localPath: "l", context: "c")
        let st = VerificationResult(ssh: true, kubeconfig: true, kubernetes: false)
        let items = Attention.derive(profiles: [p1, p2], statuses: ["b": st], inventory: nil)
        XCTAssertEqual(items.map(\.id), ["profile-a-no-hosts", "profile-b-k8s-unverified"])
        XCTAssertEqual(items[1].severity, .warn)
        let failing = Attention.derive(profiles: [p2], statuses: ["b": VerificationResult(ssh: false, kubeconfig: false, kubernetes: false)], inventory: nil)
        XCTAssertEqual(failing.first?.severity, .fail)

        let inv = Inventory(mode: "live", timestamp: "t", host: HostInfo(platform: "m", architecture: "a", cpu: 2, memoryGib: 8),
                            machines: [machine("m1", state: "Stale")], providers: [ProviderStatus(id: "v", label: "Vagrant", status: "error", message: nil)],
                            summary: InventorySummary(running: 1, cpu: 4, memoryGib: 16, diskGib: 1, unknownResources: 0, warnings: []))
        let ids = Attention.derive(profiles: [], statuses: [:], inventory: inv).map(\.id)
        XCTAssertEqual(ids, ["machine-stale-m1", "infra-memory-over-allocated", "infra-cpu-over-allocated", "provider-error-v"])
    }

    func testGroupMachines() {
        let groups = GroupMachines.groupIdentical([machine("1", name: "a"), machine("2", name: "b", state: "stopped"), machine("3", name: "c")])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].machines.map(\.id), ["1", "3"])
        XCTAssertEqual(groups[0].representative.id, "1")
        XCTAssertEqual(GroupMachines.groupIdentical([machine("1", ips: ["a", "b"]), machine("2", ips: ["b", "a"])]).count, 1)
    }

    func testHostsConflicts() {
        XCTAssertTrue(HostsConflicts.isSafeProfileId("ok_id-1"))
        XCTAssertFalse(HostsConflicts.isSafeProfileId(""))
        XCTAssertFalse(HostsConflicts.isSafeProfileId("bad id"))
        XCTAssertFalse(HostsConflicts.isSafeProfileId("../x"))
        XCTAssertFalse(HostsConflicts.isSafeProfileId(String(repeating: "a", count: 65)))
        func c(_ h: String, owner: String?, win: Bool) -> HostnameConflict {
            HostnameConflict(hostname: h, ourIp: "10.0.0.1", otherIp: "10.0.0.2", otherOwner: owner, weWin: win)
        }
        let g = HostsConflicts.groupBlocking([
            c("a", owner: "other", win: false), c("b", owner: "other", win: false), c("c", owner: "me", win: false),
            c("d", owner: "bad id", win: false), c("e", owner: nil, win: false), c("f", owner: "x", win: true),
        ], currentProfileId: "me")
        XCTAssertEqual(g.owners.count, 1)
        XCTAssertEqual(g.owners[0].hosts.map(\.hostname), ["a", "b"])
        XCTAssertEqual(g.unmanaged.map(\.hostname), ["e"])
        XCTAssertTrue(HostsConflicts.hasBlocking(g))
        XCTAssertFalse(HostsConflicts.hasBlocking(HostsConflicts.groupBlocking([], currentProfileId: "me")))
    }

    func testDeletePlanText() {
        let t = DeleteTarget(provider: .vagrant, name: "web", projectDir: "/p", vagrantId: "id1", machineIdentity: nil, deleteKind: .destroy)
        let plan = DeletePlan(targets: [t, DeleteTarget(provider: .colima, name: "c", projectDir: nil, vagrantId: nil, machineIdentity: nil, deleteKind: .destroy)],
                              staleEntries: [StaleEntry(vagrantId: "s", machineName: "old", projectDir: "/q")])
        let text = DeletePlanText.describe(plan)
        XCTAssertTrue(text.hasPrefix("- web (vagrant destroy in /p, id id1)\n- c (colima)\n\nThis removes every stale"))
        XCTAssertTrue(text.hasSuffix("- old (/q, id s)"))
    }

    func testStatusPills() {
        XCTAssertEqual(StatusPills.machineState("Running"), StatusPillConfig(variant: .success, label: "running"))
        XCTAssertEqual(StatusPills.machineState("weird").variant, .idle)
        XCTAssertEqual(StatusPills.machineState("").label, "unknown")
        XCTAssertEqual(StatusPills.provider("not-installed").label, "not installed")
        XCTAssertEqual(StatusPills.provider("ERROR").variant, .danger)
        XCTAssertEqual(StatusPills.k8s("none").variant, .idle)
        XCTAssertEqual(StatusPills.k8s("v1.30").variant, .info)
    }

    func testRail() {
        XCTAssertTrue(Rail.derive(profile: nil, lastResult: nil, status: nil).allSatisfy { $0.state == .idle })
        var p = Profile(id: "a", name: "A", hosts: [host("h1"), host("h2")])
        p.bootstrap.enabled = true
        p.kubeconfig = KubeconfigSource(remotePath: "r", controlPlane: "h1", localPath: "l", context: "c")
        let ok = SessionResult(hosts: [HostStageResult(host: "h1", reachable: true, detail: ""), HostStageResult(host: "h2", reachable: true, detail: "")],
                               verification: VerificationResult(ssh: true, kubeconfig: true, kubernetes: true, kubernetesVersion: "v1.30"))
        let steps = Rail.derive(profile: p, lastResult: ok, status: nil)
        XCTAssertEqual(steps.map(\.state), [.ok, .ok, .ok, .ok, .ok])
        XCTAssertEqual(steps[4].detail, "v1.30")
        let half = SessionResult(hosts: [HostStageResult(host: "h1", reachable: true, detail: ""), HostStageResult(host: "h2", reachable: false, detail: "")])
        let s2 = Rail.derive(profile: p, lastResult: half, status: VerificationResult(ssh: true, kubeconfig: false, kubernetes: false))
        XCTAssertEqual(s2[1].detail, "1 unreachable")
        XCTAssertEqual(s2[2].state, .warn)
        XCTAssertEqual(s2[3].state, .warn)
        XCTAssertEqual(s2[4].state, .fail)
        p.kubeconfig = nil
        XCTAssertEqual(Rail.derive(profile: p, lastResult: nil, status: nil)[4].state, .skipped)
        XCTAssertEqual(Rail.derive(profile: p, lastResult: nil, status: nil, activity: .testing)[2].state, .running)
    }

    func testMessages() {
        let p = Profile(id: "a", name: "A", hosts: [host("h1")])
        let fail = Messages.test([HostStageResult(host: "h1", reachable: false, detail: "  ")], p)
        XCTAssertEqual(fail.title, "Test Connection: 1 of 1 host(s) unreachable")
        XCTAssertEqual(fail.details, ["h1 (192.0.2.1:22): SSH connection failed"])
        XCTAssertEqual(Messages.test([HostStageResult(host: "h1", reachable: true, detail: "")], p).type, .success)

        let res = ConnectionResult(hosts: [HostStageResult(host: "h1", reachable: true, detail: "")], aliasesWritten: true, kubeconfig: nil,
                                   verification: VerificationResult(ssh: true, kubeconfig: false, kubernetes: false), endpoints: [], errors: [])
        XCTAssertEqual(Messages.connect(res, p).title, "Connect & Sync completed successfully")
        var bad = res; bad.hosts[0].reachable = false
        XCTAssertEqual(Messages.connect(bad, p).title, "Connect & Sync failed")
        XCTAssertEqual(Messages.deleteProfileConfirm(p).confirmLabel, "Delete Profile")
    }

    func testLoginMessages() {
        XCTAssertTrue(LoginMessages.loginError(code: " forbidden ", secretRef: "ns/s", serviceName: "svc").contains("ns/s"))
        XCTAssertTrue(LoginMessages.loginError(code: "unsupported_service", secretRef: "ns/s", serviceName: "svc").contains("svc"))
        XCTAssertTrue(LoginMessages.loginError(code: "garbage", secretRef: "ns/s", serviceName: "svc").hasPrefix("kubectl failed"))
        XCTAssertNil(LoginMessages.translateCode("some other error"))
        XCTAssertNotNil(LoginMessages.translateCode("forbidden_caller"))
    }
}
