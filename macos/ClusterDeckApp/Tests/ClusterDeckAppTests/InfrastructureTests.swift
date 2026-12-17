import XCTest
@testable import ClusterDeckApp

@MainActor
final class InfrastructureTests: XCTestCase {
    private func machine(_ id: String, name: String, env: String = "dev", runtime: String = "colima", orch: String? = nil,
                         ips: [String] = ["10.0.0.1"], k8s: String = "none", del: DeleteKind? = .destroy, created: Int64? = nil) -> Machine {
        Machine(id: id, runtimeId: "rt-\(id)", name: name, runtime: runtime, orchestrator: orch, environment: env, state: "running",
                cpu: 2, memoryGib: 4, diskGib: 60, diskUsedGib: nil, createdAt: created, ips: ips, kubernetes: k8s, deleteKind: del)
    }

    private let planJSON = #"{"targets":[{"provider":"colima","name":"a","delete_kind":"destroy"}],"stale_entries":[]}"#
    private let invJSON = #"{"mode":"live","timestamp":"2026-01-01T00:00:00Z","host":{"platform":"m","architecture":"a","cpu":8,"memory_gib":16},"machines":[],"providers":[],"summary":{"running":0,"cpu":0,"memory_gib":0,"disk_gib":0,"unknown_resources":0,"warnings":[]}}"#

    private func make(_ mock: MockBackend) -> (InfrastructureModel, StatusStore, InventoryStore, ProfilesStore) {
        let api = ClusterDeckAPI(backend: mock)
        let inv = InventoryStore(api: api, defaults: UserDefaults(suiteName: "infra.tests.\(UUID())")!)
        let profiles = ProfilesStore(api: api)
        let status = StatusStore()
        mock.stub("discover_inventory", json: invJSON)
        mock.stub("detect_local_hosts", json: "[]")
        mock.stub("list_profiles", json: "[]")
        mock.stub("list_invalid_profiles_cmd", json: "[]")
        return (InfrastructureModel(api: api, inventory: inv, profiles: profiles, status: status), status, inv, profiles)
    }

    private func hostJSON(_ provider: String = "colima", name: String = "default", status: String = "Running") -> String {
        #"{"provider":"\#(provider)","instance_name":"\#(name)","status":"\#(status)","host_name":"h","address":"192.0.2.10","port":22,"user":"u","identity_file":null,"runtime":"docker","kube_context":null,"kube_remote_path":null,"arch":"aarch64","cpus":2,"memory_bytes":2147483648,"disk_bytes":null,"docker_context":"colima","volatile_forward":null}"#
    }

    func testFilterGroupsKeepsOrderAndMatchesIpOrchestrator() {
        let ms = [machine("1", name: "web", env: "b"), machine("2", name: "db", env: "a", orch: "vagrant", ips: ["192.0.2.5"]),
                  machine("3", name: "cache", env: "b")]
        XCTAssertEqual(InfrastructureLogic.filteredGroups(ms, query: "").map(\.environment), ["b", "a"])
        XCTAssertEqual(InfrastructureLogic.filteredGroups(ms, query: " VAGRANT ").map(\.environment), ["a"])
        XCTAssertEqual(InfrastructureLogic.filteredGroups(ms, query: "192.0.2").first?.machines.map(\.id), ["2"])
        XCTAssertTrue(InfrastructureLogic.filteredGroups(ms, query: "zzz").isEmpty)
    }

    func testEligibilityDeletableK8sAndSummary() {
        let ms = [machine("1", name: "a"), machine("2", name: "b", k8s: "v1.30", del: nil)]
        XCTAssertTrue(InfrastructureLogic.isEligible(ms, live: true))
        XCTAssertFalse(InfrastructureLogic.isEligible(ms, live: false))
        XCTAssertFalse(InfrastructureLogic.isEligible([machine("3", name: "x", env: "lab", runtime: "vbox")], live: true))
        XCTAssertFalse(InfrastructureLogic.isDeletable(ms, live: true))
        XCTAssertTrue(InfrastructureLogic.isDeletable([ms[0]], live: true))
        XCTAssertFalse(InfrastructureLogic.isDeletable([ms[0]], live: false))
        XCTAssertTrue(InfrastructureLogic.k8sDetected(ms))
        XCTAssertFalse(InfrastructureLogic.k8sDetected([ms[0]]))
        XCTAssertEqual(InfrastructureLogic.groupSummary(["a", "b", "c", "d"]), "a, b +2")
        XCTAssertEqual(InfrastructureLogic.groupSummary(["a", "b"]), "a, b")
        XCTAssertEqual(InfrastructureLogic.earliestCreated([machine("1", name: "a", created: 5), machine("2", name: "b", created: 3), machine("3", name: "c")]), 3)
        XCTAssertNil(InfrastructureLogic.earliestCreated([machine("1", name: "a")]))
    }

    func testAutoOpenRevealsHiddenFilterHit() {
        let g = GroupMachines.groupIdentical([machine("1", name: "alpha"), machine("2", name: "beta")])[0]
        XCTAssertTrue(InfrastructureLogic.autoOpen(g, query: "beta"))
        XCTAssertFalse(InfrastructureLogic.autoOpen(g, query: "alpha"))
        XCTAssertFalse(InfrastructureLogic.autoOpen(g, query: ""))
        let (model, _, _, _) = make(MockBackend())
        model.filter = "beta"
        XCTAssertTrue(model.isGroupOpen(environment: "dev", group: g))
        model.toggleGroup(environment: "dev", group: g)
        XCTAssertFalse(model.isGroupOpen(environment: "dev", group: g))
        model.toggleEnv("dev")
        XCTAssertFalse(model.isExpanded("dev"))
    }

    func testPlanDeleteGroupThenRunSuccessRefreshes() async {
        let mock = MockBackend()
        let (model, status, _, _) = make(mock)
        mock.stub("plan_environment_delete", json: planJSON)
        await model.planDeleteGroup("dev")
        XCTAssertEqual(model.deleteEnv?.environment, "dev")
        XCTAssertFalse(model.busy.isBusy("dev"))

        mock.stub("delete_environment_group", json: #"{"environment":"dev","results":[{"name":"a","success":true,"message":""}]}"#)
        await model.runDeleteGroup(model.deleteEnv!)
        XCTAssertNil(model.deleteEnv)
        XCTAssertEqual(status.statusMessage?.type, .success)
        XCTAssertEqual(status.statusMessage?.title, "Deleted group \"dev\" (1 machine)")
        let cmds = mock.calls.map(\.command)
        XCTAssertTrue(cmds.contains("delete_environment_group"))
        XCTAssertEqual(cmds.filter { $0 == "discover_inventory" }.count, 1)
        XCTAssertTrue(cmds.contains("detect_local_hosts"))
        // The plan is sent back unchanged.
        XCTAssertTrue(mock.calls.first { $0.command == "delete_environment_group" }!.argsJson.contains("\"targets\""))
    }

    func testGroupDeletePartialFailureAndErrors() async {
        let mock = MockBackend()
        let (model, status, _, _) = make(mock)
        mock.stubError("plan_environment_delete", message: "nope")
        await model.planDeleteGroup("dev")
        XCTAssertNil(model.deleteEnv)
        XCTAssertEqual(status.statusMessage?.title, "Cannot delete group \"dev\"")
        XCTAssertEqual(status.statusMessage?.details, ["nope"])

        mock.stub("delete_environment_group", json: #"{"environment":"dev","results":[{"name":"a","success":true,"message":""},{"name":"b","success":false,"message":"locked"}]}"#)
        await model.runDeleteGroup(PendingEnvDelete(environment: "dev", plan: DeletePlan(targets: [], staleEntries: [])))
        XCTAssertEqual(status.statusMessage?.type, .error)
        XCTAssertEqual(status.statusMessage?.title, "Group \"dev\": 1 of 2 machines failed to delete")
        XCTAssertEqual(status.statusMessage?.details, ["b: locked"])

        mock.stubError("delete_environment_group", message: "plan changed")
        model.deleteEnv = PendingEnvDelete(environment: "dev", plan: DeletePlan(targets: [], staleEntries: []))
        await model.runDeleteGroup(model.deleteEnv!)
        XCTAssertNil(model.deleteEnv)
        XCTAssertEqual(status.statusMessage?.title, "Failed to delete group \"dev\"")
    }

    func testPlanDeleteMachineUsesVagrantDirOrColimaRuntimeId() async {
        let mock = MockBackend()
        let (model, _, _, _) = make(mock)
        mock.stub("plan_local_runtime_delete", json: planJSON)
        await model.planDeleteMachine(machine("1", name: "node1", env: "/projects/lab", runtime: "virtualbox", orch: "vagrant"))
        var args = mock.calls.last!.argsJson
        XCTAssertTrue(args.contains("\"provider\":\"vagrant\"") && args.contains("node1") && args.contains("projects\\/lab"), args)
        XCTAssertEqual(model.deleteMachine?.machine.id, "1")

        await model.planDeleteMachine(machine("2", name: "dev"))
        args = mock.calls.last!.argsJson
        XCTAssertTrue(args.contains("\"provider\":\"colima\"") && args.contains("rt-2") && !args.contains("project_dir"), args)

        mock.stub("delete_local_runtime", json: #"{"success":false,"message":"busy"}"#)
        let (m2, st2, _, _) = make(mock)
        await m2.runDeleteMachine(PendingMachineDelete(machine: machine("2", name: "dev"), plan: DeletePlan(targets: [], staleEntries: [])))
        XCTAssertEqual(st2.statusMessage?.title, "dev: delete failed")
        XCTAssertEqual(st2.statusMessage?.details, ["busy"])
        XCTAssertNil(m2.deleteMachine)
    }

    func testSetUpClusterCreatesSelectsAndReturnsId() async {
        let mock = MockBackend()
        let (model, status, _, profiles) = make(mock)
        mock.stub("create_profile_from_environment", json: #"{"profile_id":"lab","created":true,"updated_hosts":[]}"#)
        let id = await model.setUpCluster("lab")
        XCTAssertEqual(id, "lab")
        XCTAssertEqual(status.statusMessage?.title, "Cluster lab created")
        XCTAssertEqual(profiles.selectedId, "lab")
        XCTAssertTrue(mock.calls.map(\.command).contains("list_profiles"))

        mock.stub("create_profile_from_environment", json: #"{"profile_id":"lab","created":false,"updated_hosts":["cp1"]}"#)
        _ = await model.setUpCluster("lab")
        XCTAssertEqual(status.statusMessage?.title, "Cluster lab updated (cp1 refreshed)")

        mock.stubError("create_profile_from_environment", message: "bad env")
        let none = await model.setUpCluster("lab")
        XCTAssertNil(none)
        XCTAssertEqual(status.statusMessage?.title, "Failed to create cluster profile")
        XCTAssertFalse(model.busy.isBusy("lab"))
    }

    func testBecomingVisibleRefreshesInventoryAndRuntimes() async {
        let mock = MockBackend()
        let (model, _, inv, _) = make(mock)
        mock.stub("detect_local_hosts", json: "[\(hostJSON())]")
        await model.didBecomeVisible()
        XCTAssertNotNil(inv.inventory)
        XCTAssertEqual(model.runtime.hosts.map(\.instanceName), ["default"])
    }

    func testLifecycleStartReportsResultAndBusyClears() async {
        let mock = MockBackend()
        let (model, status, _, _) = make(mock)
        let host = try! ClusterDeckJSON.decoder.decode(DiscoveredLocalHost.self, from: Data(hostJSON(status: "Stopped").utf8))
        mock.stub("start_local_runtime", json: #"{"success":true,"message":"ok"}"#)
        await model.runtime.runLifecycle(host, .start)
        XCTAssertEqual(status.statusMessage?.title, "default: start succeeded")
        XCTAssertTrue(mock.calls.last { $0.command == "start_local_runtime" }!.argsJson.contains("\"provider\":\"colima\""))
        XCTAssertFalse(model.runtime.busy.isBusy(LocalRuntimeModel.instanceKey(host)))

        mock.stub("stop_local_runtime", json: #"{"success":false,"message":"locked"}"#)
        model.runtime.lifecycleConfirm = PendingLifecycle(action: .stop, host: host)
        await model.runtime.confirmLifecycle()
        XCTAssertNil(model.runtime.lifecycleConfirm)
        XCTAssertEqual(status.statusMessage?.title, "default: stop failed")
        XCTAssertEqual(status.statusMessage?.details, ["locked"])

        mock.stubError("restart_local_runtime", message: "boom")
        await model.runtime.runLifecycle(host, .restart)
        XCTAssertEqual(status.statusMessage?.title, "Failed to restart default")
    }

    func testVagrantHostsHaveNoLifecycleOrDelete() async {
        let mock = MockBackend()
        let (model, _, _, _) = make(mock)
        let host = try! ClusterDeckJSON.decoder.decode(DiscoveredLocalHost.self, from: Data(hostJSON("vagrant").utf8))
        XCTAssertNil(InfrastructureLogic.lifecycleProvider("vagrant"))
        await model.runtime.runLifecycle(host, .start)
        await model.runtime.planDelete(host)
        XCTAssertFalse(mock.calls.map(\.command).contains("start_local_runtime"))
        XCTAssertFalse(mock.calls.map(\.command).contains("plan_local_runtime_delete"))
    }

    func testHostDeleteFlowAndShellNotes() async {
        let mock = MockBackend()
        let (model, status, _, _) = make(mock)
        let host = try! ClusterDeckJSON.decoder.decode(DiscoveredLocalHost.self, from: Data(hostJSON().utf8))
        mock.stub("plan_local_runtime_delete", json: planJSON)
        await model.runtime.planDelete(host)
        XCTAssertNotNil(model.runtime.deleteHost)
        mock.stub("delete_local_runtime", json: #"{"success":true,"message":""}"#)
        await model.runtime.runDelete(model.runtime.deleteHost!)
        XCTAssertNil(model.runtime.deleteHost)
        XCTAssertEqual(status.statusMessage?.title, "default: delete succeeded")
        XCTAssertTrue(mock.calls.map(\.command).contains("discover_inventory")) // onChanged

        mock.stub("open_local_runtime_shell", json: #""Terminal not found""#)
        await model.runtime.openShell(host)
        XCTAssertEqual(status.statusMessage?.type, .warning)
        mock.stubError("open_local_runtime_context", message: "no ctx")
        await model.runtime.openContext(host)
        XCTAssertEqual(status.statusMessage?.title, "Failed to open runtime context for default")
    }

    func testRuntimeInfoText() throws {
        let host = try ClusterDeckJSON.decoder.decode(DiscoveredLocalHost.self, from: Data(hostJSON().utf8))
        let text = InfrastructureLogic.runtimeInfoText(host)
        XCTAssertTrue(text.contains("Memory: 2.0 GiB"))
        XCTAssertTrue(text.contains("Disk: —"))
        XCTAssertTrue(text.contains("Address: 192.0.2.10:22"))
        XCTAssertTrue(text.contains("Kube context: —"))
    }
}
