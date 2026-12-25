import XCTest
@testable import ClusterDeckApp

@MainActor
final class ProfileEditorModelTests: XCTestCase {
    private func sample() -> Profile {
        Profile(id: "lab", name: "Lab",
                hosts: [Host(name: "m1", address: "10.0.0.10", port: 22, user: "root")],
                kubeconfig: KubeconfigSource(remotePath: "/etc/kubernetes/admin.conf", controlPlane: "m1",
                                             localPath: "~/.clusterdeck/kubeconfigs/lab.yaml", context: "lab"),
                approvedDnsZones: ["lab.example.invalid"])
    }

    private func detected(_ name: String, instance: String = "proj/default", provider: String = "Lima",
                          address: String = "10.0.0.5", port: Int = 22, volatile: Bool = false,
                          kube: String? = nil) -> DiscoveredLocalHost {
        DiscoveredLocalHost(provider: provider, instanceName: instance, status: "Running", hostName: name,
                            address: address, port: port, user: "vagrant", identityFile: "/k/id",
                            runtime: nil, kubeContext: kube, kubeRemotePath: kube == nil ? nil : "/x/admin.conf",
                            arch: nil, cpus: nil, memoryBytes: nil, diskBytes: nil, dockerContext: nil,
                            volatileForward: volatile)
    }

    private func api(_ mock: MockBackend) -> ClusterDeckAPI { ClusterDeckAPI(backend: mock) }

    func testControlPlaneNameRuleMatchesCore() {
        for name in ["Master-1", "cp1", "server", "k3s-server-1"] {
            XCTAssertTrue(ProfileEditorModel.isControlPlaneName(name), name)
        }
        for name in ["nfs-server", "db_server", "worker-1", "observer", "cp\u{0661}", "server\u{00B2}"] {
            XCTAssertFalse(ProfileEditorModel.isControlPlaneName(name), name)
        }
    }

    func testRedetectWithoutContextKeepsKubeconfigAndRemapsControlPlane() {
        let m = ProfileEditorModel(initial: sample())
        m.applyAllFromGroup([detected("node-1"), detected("server-1")])
        XCTAssertTrue(m.draft.useKubeconfig)
        XCTAssertEqual(m.draft.kubeControlPlane, "server-1")
        XCTAssertEqual(m.draft.kubeContext, "lab")
        XCTAssertEqual(m.draft.kubeRemotePath, "/etc/kubernetes/admin.conf")

        let fresh = ProfileEditorModel(initial: nil)
        fresh.applyDetectedHost(detected("node-1"))
        XCTAssertFalse(fresh.draft.useKubeconfig)
    }

    func testVagrantDetectionPersistsProjectSource() {
        var host = detected("m1", provider: "Vagrant")
        host.vagrantProjectDir = "/proj"
        let m = ProfileEditorModel(initial: nil)
        m.applyDetectedHost(host)
        XCTAssertEqual(m.buildProfile().localRuntime, LocalRuntimeSource(provider: .vagrant, instance: "/proj"))

        var other = detected("m2", provider: "Vagrant", address: "10.0.0.6")
        other.vagrantProjectDir = "/other"
        m.applyDetectedHost(other)
        XCTAssertNil(m.buildProfile().localRuntime)
    }

    func testVagrantHostAddedToHandTypedHostsLeavesProfileUnbound() {
        let m = ProfileEditorModel(initial: sample())
        var host = detected("default", provider: "Vagrant", address: "10.0.0.6")
        host.vagrantProjectDir = "/proj"
        m.applyDetectedHost(host)
        XCTAssertEqual(m.draft.hosts.count, 2)
        XCTAssertNil(m.buildProfile().localRuntime)
    }

    func testSameNamedVagrantProjectsStaySeparateAndUnbound() {
        var a = detected("default", instance: "app/default", provider: "Vagrant")
        a.vagrantProjectDir = "/one/app"
        var b = detected("default", instance: "app/default", provider: "Vagrant", address: "10.0.0.6")
        b.vagrantProjectDir = "/two/app"
        let m = ProfileEditorModel(initial: nil)
        m.detectedHosts = [a, b]
        XCTAssertEqual(m.groupedDetected.count, 2)
        XCTAssertEqual(Set(m.groupedDetected.map(\.id)).count, 2)

        m.applyAllFromGroup([a, b])
        XCTAssertNil(m.buildProfile().localRuntime)
        m.applyAllFromGroup([a])
        XCTAssertEqual(m.buildProfile().localRuntime, LocalRuntimeSource(provider: .vagrant, instance: "/one/app"))
    }

    func testDirtyTracking() {
        let m = ProfileEditorModel(initial: sample())
        XCTAssertFalse(m.isDirty)
        m.draft.name = "Other"
        XCTAssertTrue(m.isDirty)
        m.draft.name = "Lab"
        XCTAssertFalse(m.isDirty)
        m.addHost()
        XCTAssertTrue(m.isDirty)
        m.removeHost(id: m.draft.hosts[1].id)
        XCTAssertFalse(m.isDirty)
    }

    func testValidationMessages() {
        let m = ProfileEditorModel(initial: nil)
        XCTAssertEqual(m.validate(), "Profile ID is required.")
        m.draft.id = "Bad ID"
        XCTAssertEqual(m.validate(), "Profile ID must contain only lowercase letters, numbers, hyphens (-), and underscores (_).")
        m.draft.id = "ok_id-1"
        XCTAssertEqual(m.validate(), "Profile Name is required.")
        m.draft.name = "N"
        XCTAssertEqual(m.validate(), "At least one host is required.")
        m.addHost()
        XCTAssertEqual(m.validate(), "Host #1 must have a name, address, and user.")
        m.draft.hosts[0].address = "192.0.2.1"
        XCTAssertNil(m.validate())
        m.setUseBastion(true)
        XCTAssertEqual(m.validate(), "Bastion host must have a name, address, and user.")
        m.draft.bastion.address = "192.0.2.2"
        XCTAssertNil(m.validate())
        m.setUseKubeconfig(true)
        XCTAssertEqual(m.draft.kubeControlPlane, "host-1")
        m.draft.kubeContext = ""
        XCTAssertEqual(m.validate(), "Kubeconfig context name is required.")
    }

    func testEditingSkipsIdPatternAndCoreMirrorRules() {
        let m = ProfileEditorModel(initial: sample())
        XCTAssertNil(m.validate())
        m.draft.ssoUsernameTemplate = "x-{key}-{key}"
        XCTAssertNotNil(m.validate())
        m.draft.ssoUsernameTemplate = "beluga-{key}"
        XCTAssertNil(m.validate())
        m.draft.gatewayAddress = "0.0.0.0"
        XCTAssertNotNil(m.validate())
        m.draft.gatewayAddress = "203.0.113.10\n127.0.0.1"
        XCTAssertNotNil(m.validate())
        m.draft.gatewayAddress = "203.0.113.10"
        XCTAssertNil(m.validate())
        m.draft.hosts[0].user = "-oProxyCommand=x"
        XCTAssertNotNil(m.validate())
    }

    func testRenameHostFollowsControlPlaneAndRemoveFallsBack() {
        let m = ProfileEditorModel(initial: sample())
        m.addHost()
        m.renameHost(id: m.draft.hosts[0].id, to: "cp")
        XCTAssertEqual(m.draft.kubeControlPlane, "cp")
        m.removeHost(id: m.draft.hosts[0].id)
        XCTAssertEqual(m.draft.kubeControlPlane, "host-2")
    }

    func testBuildProfileTrimsKeepsCasAndZonesAndDefaultsNumbers() {
        let m = ProfileEditorModel(initial: sample())
        m.draft.hosts[0].port = "abc"
        m.draft.hosts[0].identityFile = "  "
        m.draft.gatewayAddress = " 203.0.113.10 "
        m.draft.ssoUsernameTemplate = ""
        m.draft.useBootstrap = true
        m.draft.bootstrapRetries = "0"
        m.draft.bootstrapRetryDelay = "7"
        let p = m.buildProfile()
        XCTAssertEqual(p.hosts[0].port, 22)
        XCTAssertNil(p.hosts[0].identityFile)
        XCTAssertEqual(p.gatewayAddress, "203.0.113.10")
        XCTAssertNil(p.ssoUsernameTemplate)
        XCTAssertEqual(p.bootstrap.retries, 3)
        XCTAssertEqual(p.bootstrap.retryDelaySecs, 7)
        XCTAssertEqual(p.approvedDnsZones, ["lab.example.invalid"])
        XCTAssertEqual(p.kubeconfig?.localPath, "~/.clusterdeck/kubeconfigs/lab.yaml")
    }

    func testApplyDetectedHostPrefillsIdentityAndKubeconfig() {
        let m = ProfileEditorModel(initial: nil)
        m.detectedHosts = [detected("cp1", kube: "ctx")]
        m.applyDetectedHost(detected("cp1", kube: "ctx"))
        XCTAssertEqual(m.draft.id, "lima-proj")
        XCTAssertEqual(m.draft.name, "proj (Lima)")
        XCTAssertEqual(m.draft.hosts.count, 1)
        XCTAssertEqual(m.draft.hosts[0].address, "10.0.0.5")
        XCTAssertEqual(m.draft.localRuntime?.provider, .lima)
        XCTAssertTrue(m.draft.useKubeconfig)
        XCTAssertEqual(m.draft.kubeContext, "ctx")
        XCTAssertEqual(m.draft.kubeRemotePath, "/x/admin.conf")
        XCTAssertNil(m.detectedHosts)
        XCTAssertNil(m.detectError)
    }

    func testApplyDetectedHostReplacesPlaceholderAndExistingAndAppends() {
        let m = ProfileEditorModel(initial: nil)
        m.addHost() // empty placeholder host-1
        m.applyDetectedHost(detected("a"))
        XCTAssertEqual(m.draft.hosts.map(\.name), ["a"])
        m.applyDetectedHost(detected("b", address: "10.0.0.6"))
        XCTAssertEqual(m.draft.hosts.map(\.name), ["a", "b"])
        m.applyDetectedHost(detected("b", address: "10.0.0.7"))
        XCTAssertEqual(m.draft.hosts.map(\.address), ["10.0.0.5", "10.0.0.7"])
        XCTAssertEqual(m.draft.id, "lima-proj") // never overwritten once set
    }

    func testVolatileForwardLeavesAddressBlankAndWarns() {
        let m = ProfileEditorModel(initial: nil)
        m.applyDetectedHost(detected("vm1", address: "127.0.0.1", port: 2222, volatile: true))
        XCTAssertEqual(m.draft.hosts[0].address, "")
        XCTAssertEqual(m.draft.hosts[0].port, "22")
        XCTAssertTrue(m.detectError?.contains("VM \"vm1\"") == true)
        m.applyAllFromGroup([detected("a", volatile: true), detected("b", volatile: true)])
        XCTAssertTrue(m.detectError?.contains("VMs (a, b)") == true)
    }

    func testStoppedRedetectKeepsSavedAddressAndIdentityAndBinds() {
        let saved = Profile(id: "vg", name: "VG", hosts: [Host(
            name: "default", address: "192.168.56.10", port: 2200, user: "vagrant", identityFile: "/mine/key")])
        var stopped = detected("default", provider: "Vagrant", address: "127.0.0.1", port: 2222, volatile: true)
        stopped.vagrantProjectDir = "/proj"
        stopped.status = "stopped"
        for applyAll in [false, true] {
            let m = ProfileEditorModel(initial: saved)
            if applyAll { m.applyAllFromGroup([stopped]) } else { m.applyDetectedHost(stopped) }
            let host = m.buildProfile().hosts[0]
            XCTAssertEqual(host.address, "192.168.56.10")
            XCTAssertEqual(host.port, 2200)
            XCTAssertEqual(host.identityFile, "/mine/key")
            XCTAssertEqual(m.buildProfile().localRuntime, LocalRuntimeSource(provider: .vagrant, instance: "/proj"))
            XCTAssertNil(m.validate())
            XCTAssertNil(m.detectError)
            XCTAssertEqual(m.detectInfo,
                           "VM is stopped — kept the saved address; it will be re-resolved when the VM runs.")
        }
    }

    private func vagrantForward(_ name: String = "default", project: String = "/proj",
                                status: String = "Stopped") -> DiscoveredLocalHost {
        var h = detected(name, provider: "Vagrant", address: "127.0.0.1", port: 2222, volatile: true)
        h.vagrantProjectDir = project
        h.status = status
        return h
    }

    private func savedVagrant(source: String?, user: String = "admin") -> Profile {
        var p = Profile(id: "vg", name: "VG", hosts: [Host(
            name: "default", address: "192.168.56.10", port: 2200, user: user, identityFile: "/mine/key")])
        p.localRuntime = source.map { LocalRuntimeSource(provider: .vagrant, instance: $0) }
        return p
    }

    func testOtherProjectSameNameDoesNotKeepSavedValues() {
        for applyAll in [false, true] {
            let m = ProfileEditorModel(initial: savedVagrant(source: "/a"))
            let other = vagrantForward(project: "/b")
            if applyAll { m.applyAllFromGroup([other]) } else { m.applyDetectedHost(other) }
            XCTAssertEqual(m.draft.hosts.map(\.address), [""])
            XCTAssertEqual(m.draft.hosts[0].identityFile, "/k/id")
            XCTAssertNil(m.detectInfo)
            XCTAssertTrue(m.detectError?.contains("VM \"default\"") == true)
        }
    }

    func testRunningVolatileKeepsAddressAndTakesDetectedIdentity() {
        for applyAll in [false, true] {
            let m = ProfileEditorModel(initial: savedVagrant(source: "/proj"))
            let running = vagrantForward(status: "Running")
            if applyAll { m.applyAllFromGroup([running]) } else { m.applyDetectedHost(running) }
            let host = m.draft.hosts[0]
            XCTAssertEqual(host.address, "192.168.56.10")
            XCTAssertEqual(host.port, "2200")
            XCTAssertEqual(host.user, "vagrant")
            XCTAssertEqual(host.identityFile, "/k/id")
            XCTAssertNil(m.detectError)
            XCTAssertEqual(m.detectInfo, "Kept the saved address; the VM's private IP could not be detected.")
        }
    }

    func testStoppedKeepFillsEmptyUser() {
        let m = ProfileEditorModel(initial: savedVagrant(source: "/proj", user: ""))
        m.applyDetectedHost(vagrantForward())
        XCTAssertEqual(m.draft.hosts[0].user, "vagrant")
        XCTAssertEqual(m.draft.hosts[0].identityFile, "/mine/key")
    }

    func testStoppedKeepOnUnboundProfileDoesNotPromiseReresolution() {
        let m = ProfileEditorModel(initial: savedVagrant(source: nil))
        m.applyAllFromGroup([vagrantForward(), vagrantForward("other", project: "/b")])
        XCTAssertNil(m.draft.localRuntime)
        XCTAssertEqual(m.detectInfo, "VM is stopped — kept the saved address.")
    }

    func testApplyAllReportsKeptAndMissingHosts() {
        let m = ProfileEditorModel(initial: savedVagrant(source: "/proj"))
        m.applyAllFromGroup([vagrantForward(), vagrantForward("worker")])
        XCTAssertEqual(m.draft.hosts.map(\.address), ["192.168.56.10", ""])
        XCTAssertTrue(m.detectError?.contains("VM \"worker\"") == true)
        XCTAssertEqual(m.detectInfo,
                       "VM is stopped — kept the saved address; it will be re-resolved when the VM runs.")
    }

    func testRunningRedetectUpdatesSavedAddress() {
        let m = ProfileEditorModel(initial: sample())
        m.applyDetectedHost(detected("m1", address: "10.0.0.99"))
        XCTAssertEqual(m.draft.hosts.map(\.address), ["10.0.0.99"])
        XCTAssertEqual(m.draft.hosts[0].identityFile, "/k/id")
        XCTAssertNil(m.detectInfo)
    }

    func testRuntimeProviderDetectionSource() {
        XCTAssertEqual(LocalRuntimeProvider.colima.detectionSource, "Colima")
        XCTAssertEqual(LocalRuntimeProvider.lima.detectionSource, "Lima")
        XCTAssertEqual(LocalRuntimeProvider.vagrant.detectionSource, "the Vagrant project")
    }

    func testApplyAllPicksMasterForKubeconfigAndGrouping() {
        let m = ProfileEditorModel(initial: nil)
        let items = [detected("worker1", instance: "Colima", provider: "Colima"),
                     detected("k8s-master", instance: "Colima", provider: "Colima", kube: "c")]
        m.detectedHosts = items + [detected("x", instance: "proj/a")]
        XCTAssertEqual(m.groupedDetected.map(\.name), ["Colima (Colima)", "Lima: proj"])
        m.applyAllFromGroup(items)
        XCTAssertEqual(m.draft.kubeControlPlane, "k8s-master")
        XCTAssertEqual(m.draft.localRuntime?.provider, .colima)
        XCTAssertEqual(m.draft.hosts.count, 2)
    }

    func testDetectLocalEmptyAndError() async {
        let mock = MockBackend()
        mock.stub("detect_local_hosts", json: "[]")
        let m = ProfileEditorModel(initial: nil)
        await m.detectLocal(api: api(mock))
        XCTAssertEqual(m.detectError, "No local VMs found (Colima or Lima is not running or not installed).")
        mock.stubError("detect_local_hosts", message: "boom")
        await m.detectLocal(api: api(mock))
        XCTAssertEqual(m.detectError, "boom")
        XCTAssertFalse(m.detectingLocal)
    }

    func testSaveSendsFingerprintAndClearsDirty() async throws {
        let mock = MockBackend()
        mock.stub("get_profile_fingerprint_cmd", json: "\"fp1\"")
        mock.stub("save_profile", json: "null")
        let m = ProfileEditorModel(initial: sample())
        await m.loadFingerprint(api: api(mock))
        XCTAssertEqual(m.baseFingerprint, "fp1")
        m.draft.name = "Renamed"
        let saved = await m.save(api: api(mock), status: nil)
        XCTAssertEqual(saved?.name, "Renamed")
        XCTAssertFalse(m.isDirty)
        let call = try XCTUnwrap(mock.calls.last { $0.command == "save_profile" })
        XCTAssertTrue(call.argsJson.contains("\"base_fingerprint\":\"fp1\""), call.argsJson)
    }

    func testSaveConflictSurfacesCoreMessageVerbatim() async {
        let mock = MockBackend()
        let msg = "this profile changed elsewhere — reload and try again"
        mock.stubError("save_profile", message: msg)
        let m = ProfileEditorModel(initial: sample())
        m.draft.name = "X"
        let saved = await m.save(api: api(mock), status: nil)
        XCTAssertNil(saved)
        XCTAssertEqual(m.saveError, msg)
        XCTAssertTrue(m.isDirty)
        XCTAssertFalse(m.saving)
    }

    func testSaveValidationFailureDoesNotCallCore() async {
        let mock = MockBackend()
        let m = ProfileEditorModel(initial: nil)
        let saved = await m.save(api: api(mock), status: nil)
        XCTAssertNil(saved)
        XCTAssertEqual(m.saveError, "Profile ID is required.")
        XCTAssertTrue(mock.calls.isEmpty)
    }

    func testSaveDnsResultsPushStatus() async {
        let mock = MockBackend()
        mock.stub("save_profile", json: #"{"conflicts":[{"zone":"a.example.invalid","kind":"unowned","profile_ids":["x"]}],"skipped_hosts":[],"prompted":false,"cancelled":false}"#)
        let status = StatusStore()
        let m = ProfileEditorModel(initial: sample())
        _ = await m.save(api: api(mock), status: status)
        XCTAssertEqual(status.statusMessage?.title, "Profile Saved with DNS Conflicts")
        XCTAssertEqual(status.statusMessage?.details, ["Local DNS updated with conflicts: a.example.invalid"])

        mock.stub("save_profile", json: #"{"conflicts":[],"skipped_hosts":[],"prompted":true,"cancelled":true}"#)
        _ = await m.save(api: api(mock), status: status)
        XCTAssertEqual(status.statusMessage?.title, "Profile Saved (DNS Incomplete)")
    }

    func testLoadLocalContexts() async {
        let mock = MockBackend()
        mock.stub("list_local_kube_contexts_cmd", json: #"[{"context_name":"c1","cluster_name":"k","user_name":"u","server":"https://192.0.2.1:6443"}]"#)
        let m = ProfileEditorModel(initial: nil)
        await m.loadLocalContexts(api: api(mock))
        XCTAssertEqual(m.localKubeContexts?.first?.contextName, "c1")
        mock.stubError("list_local_kube_contexts_cmd", message: "nope")
        await m.loadLocalContexts(api: api(mock))
        XCTAssertEqual(m.contextLoadError, "nope")
    }
}
