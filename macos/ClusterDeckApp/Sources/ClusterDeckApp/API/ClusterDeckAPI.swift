import Foundation

/// Type-erased encodable argument value.
private struct AnyArg: Encodable {
    let value: any Encodable
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}

/// JSON object of command arguments keyed by the Rust parameter names (snake_case). Optional
/// arguments that are `nil` are omitted (the core treats a missing key as `None`).
struct CommandArgs: Encodable {
    private var items: [(String, AnyArg)] = []

    init(_ pairs: (String, (any Encodable)?)...) {
        for (k, v) in pairs { if let v { items.append((k, AnyArg(value: v))) } }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (k, v) in items { try c.encode(v, forKey: AnyKey(k)) }
    }
}

/// Typed facade over the core's JSON command surface. One method per entry of the old `api` object in
/// src/api/tauri.ts (same names/order), plus the update/DNS commands the core exposes beyond it.
struct ClusterDeckAPI: Sendable {
    let backend: any ClusterDeckBackend

    init(backend: any ClusterDeckBackend = RustBackend()) { self.backend = backend }

    static let live = ClusterDeckAPI()

    // MARK: transport

    func call<T: Decodable>(_ command: String, _ args: CommandArgs = CommandArgs(), as type: T.Type = T.self) async throws -> T {
        let json = try await raw(command, args)
        do {
            return try ClusterDeckJSON.decode(T.self, from: json)
        } catch {
            throw APIError(message: "Unexpected response from `\(command)`: \(error.localizedDescription)")
        }
    }

    func callVoid(_ command: String, _ args: CommandArgs = CommandArgs()) async throws {
        _ = try await raw(command, args)
    }

    private func raw(_ command: String, _ args: CommandArgs) async throws -> String {
        let argsJson: String
        do { argsJson = try ClusterDeckJSON.encodeToString(args) } catch {
            throw APIError(message: "Could not encode arguments for `\(command)`: \(error.localizedDescription)")
        }
        do {
            return try await backend.invoke(command: command, argsJson: argsJson)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError(message: error.localizedDescription)
        }
    }

    // MARK: profiles

    func listProfiles() async throws -> [Profile] { try await call("list_profiles") }
    func getProfile(_ profileId: String) async throws -> Profile { try await call("get_profile_cmd", .init(("profile_id", profileId))) }
    func getProfileFingerprint(_ profileId: String) async throws -> String? {
        try await call("get_profile_fingerprint_cmd", .init(("profile_id", profileId)))
    }
    func listInvalidProfiles() async throws -> [InvalidProfileView] { try await call("list_invalid_profiles_cmd") }
    func deleteInvalidProfile(_ key: String, _ expectedFingerprint: String) async throws {
        try await callVoid("delete_invalid_profile_cmd", .init(("key", key), ("expected_fingerprint", expectedFingerprint)))
    }
    func saveProfile(_ profile: Profile, _ baseFingerprint: String? = nil) async throws -> DnsApplyView? {
        try await call("save_profile", .init(("profile", profile), ("base_fingerprint", baseFingerprint)))
    }
    func deleteProfile(_ profileId: String) async throws -> DnsApplyView? {
        try await call("delete_profile_cmd", .init(("profile_id", profileId)))
    }

    // MARK: connection

    func discoverHosts(_ input: String, _ port: Int? = nil) async throws -> [DiscoveredHost] {
        try await call("discover_hosts", .init(("input", input), ("port", port)))
    }
    func probeProfileHosts(_ profileId: String, _ password: String? = nil) async throws -> [HostStageResult] {
        try await call("probe_profile_hosts", .init(("profile_id", profileId), ("password", password)))
    }
    func bootstrapProfile(_ profileId: String, _ password: String) async throws -> [BootstrapResult] {
        try await call("bootstrap_profile", .init(("profile_id", profileId), ("password", password)))
    }
    func generateAliases(_ profileId: String) async throws {
        try await callVoid("generate_aliases", .init(("profile_id", profileId)))
    }
    func fetchKubeconfig(_ profileId: String, _ password: String? = nil) async throws -> KubeconfigSummary {
        try await call("fetch_kubeconfig", .init(("profile_id", profileId), ("password", password)))
    }
    func verifyProfile(_ profileId: String) async throws -> VerificationResult {
        try await call("verify_profile", .init(("profile_id", profileId)))
    }
    func getProfileStatus(_ profileId: String) async throws -> VerificationResult? {
        try await call("get_profile_status", .init(("profile_id", profileId)))
    }
    func connectProfile(_ profileId: String, _ bootstrapPassword: String? = nil, _ password: String? = nil) async throws -> ConnectionResult {
        try await call("connect_profile", .init(("profile_id", profileId), ("bootstrap_password", bootstrapPassword), ("password", password)))
    }
    func openSshSession(_ profileId: String, _ hostName: String) async throws -> String? {
        try await call("open_ssh_session", .init(("profile_id", profileId), ("host_name", hostName)))
    }

    /// ADR-0017: polled while an operation runs; `since` is the previous `next`.
    func getConnectProgress(_ profileId: String, since: Int) async throws -> ConnectProgress {
        try await call("get_connect_progress", .init(("profile_id", profileId), ("since", since)))
    }
    func diagnoseProfile(_ profileId: String) async throws -> DoctorReport {
        try await call("diagnose_profile", .init(("profile_id", profileId)))
    }

    // MARK: kubeconfig

    func backupKubeconfig(_ moveFile: Bool? = nil) async throws -> BackupKubeconfigResult {
        try await call("backup_kubeconfig", .init(("move_file", moveFile)))
    }
    func mergeKubeconfigToSystem(_ profileId: String, _ backupFirst: Bool? = nil) async throws -> MergeKubeconfigResult {
        try await call("merge_kubeconfig_to_system", .init(("profile_id", profileId), ("backup_first", backupFirst)))
    }
    func listKubeconfigBackups() async throws -> [KubeconfigBackupInfo] { try await call("list_kubeconfig_backups") }
    func restoreKubeconfigBackup(_ filename: String) async throws -> BackupKubeconfigResult {
        try await call("restore_kubeconfig_backup", .init(("filename", filename)))
    }
    func deleteKubeconfigBackup(_ filename: String) async throws {
        try await callVoid("delete_kubeconfig_backup", .init(("filename", filename)))
    }
    func getUserKubeconfigDetails(_ includeRaw: Bool? = nil) async throws -> UserKubeconfigDetails {
        try await call("get_user_kubeconfig_details", .init(("include_raw", includeRaw)))
    }
    func setCurrentContext(_ contextName: String) async throws {
        try await callVoid("set_current_context", .init(("context_name", contextName)))
    }
    func deleteUserKubeContext(_ contextName: String) async throws {
        try await callVoid("delete_user_kube_context", .init(("context_name", contextName)))
    }
    func listManagedProfileKubeconfigs() async throws -> [ManagedProfileKubeconfig] { try await call("list_managed_profile_kubeconfigs") }
    func openPathInFinder(_ path: String) async throws { try await callVoid("open_path_in_finder", .init(("path", path))) }
    func listLocalKubeContexts() async throws -> [LocalKubeContext] { try await call("list_local_kube_contexts_cmd") }

    // MARK: local runtimes

    func detectLocalHosts() async throws -> [DiscoveredLocalHost] { try await call("detect_local_hosts") }
    func startLocalRuntime(_ provider: LocalRuntimeLifecycleProvider, _ instanceName: String) async throws -> LifecycleActionResult {
        try await call("start_local_runtime", .init(("provider", provider), ("instance_name", instanceName)))
    }
    func stopLocalRuntime(_ provider: LocalRuntimeLifecycleProvider, _ instanceName: String) async throws -> LifecycleActionResult {
        try await call("stop_local_runtime", .init(("provider", provider), ("instance_name", instanceName)))
    }
    func restartLocalRuntime(_ provider: LocalRuntimeLifecycleProvider, _ instanceName: String) async throws -> LifecycleActionResult {
        try await call("restart_local_runtime", .init(("provider", provider), ("instance_name", instanceName)))
    }
    func planLocalRuntimeDelete(_ provider: LocalRuntimeDeleteProvider, _ instanceName: String, _ projectDir: String?) async throws -> DeletePlan {
        try await call("plan_local_runtime_delete", .init(("provider", provider), ("instance_name", instanceName), ("project_dir", projectDir)))
    }
    func planEnvironmentDelete(_ environment: String) async throws -> DeletePlan {
        try await call("plan_environment_delete", .init(("environment", environment)))
    }
    func deleteLocalRuntime(_ plan: DeletePlan) async throws -> LifecycleActionResult {
        try await call("delete_local_runtime", .init(("plan", plan)))
    }
    func deleteEnvironmentGroup(_ environment: String, _ plan: DeletePlan) async throws -> GroupDeleteResult {
        try await call("delete_environment_group", .init(("environment", environment), ("plan", plan)))
    }
    func openLocalRuntimeShell(_ provider: LocalRuntimeLifecycleProvider, _ instanceName: String) async throws -> String? {
        try await call("open_local_runtime_shell", .init(("provider", provider), ("instance_name", instanceName)))
    }
    func openLocalRuntimeContext(_ provider: LocalRuntimeLifecycleProvider, _ instanceName: String) async throws -> String? {
        try await call("open_local_runtime_context", .init(("provider", provider), ("instance_name", instanceName)))
    }

    // MARK: endpoints, hosts file, DNS

    func discoverClusterEndpoints(_ profileId: String) async throws -> ScanEndpointsResult {
        try await call("discover_cluster_endpoints_cmd", .init(("profile_id", profileId)))
    }
    func syncHostsFile(_ profileId: String) async throws -> SyncHostsResult {
        try await call("sync_hosts_file_cmd", .init(("profile_id", profileId)))
    }
    func getHostsFileStatus(_ profileId: String) async throws -> HostsFileStatus {
        try await call("get_hosts_file_status", .init(("profile_id", profileId)))
    }
    func removeHostsFile(_ profileId: String) async throws -> SyncHostsResult {
        try await call("remove_hosts_file_cmd", .init(("profile_id", profileId)))
    }
    func localDnsStatus() async throws -> LocalDnsStatus { try await call("local_dns_status") }
    func suggestDnsZones(_ hosts: [String]) async throws -> SuggestedDnsZones {
        try await call("suggest_dns_zones", .init(("hosts", hosts)))
    }
    func approveDnsZone(_ profileId: String, _ zone: String) async throws -> DnsApplyView {
        try await call("approve_dns_zone", .init(("profile_id", profileId), ("zone", zone)))
    }
    /// Core commands not in the Tauri-era facade.
    func revokeDnsZone(_ profileId: String, _ zone: String) async throws -> DnsApplyView {
        try await call("revoke_dns_zone", .init(("profile_id", profileId), ("zone", zone)))
    }
    func switchDnsZoneOwner(_ zone: String, _ toProfile: String) async throws -> DnsApplyView {
        try await call("switch_dns_zone_owner", .init(("zone", zone), ("to_profile", toProfile)))
    }
    func localDnsDisable() async throws -> LocalDnsDisableResult { try await call("local_dns_disable") }

    // MARK: settings

    func getAppSettings() async throws -> AppSettings { try await call("get_app_settings") }
    func setAppSettings(_ settings: AppSettings) async throws { try await callVoid("set_app_settings", .init(("settings", settings))) }
    func listInstalledApps() async throws -> InstalledApps { try await call("list_installed_apps") }
    func openUrlInBrowser(_ url: String) async throws -> String? { try await call("open_url_in_browser", .init(("url", url))) }

    // MARK: CA trust

    func discoverClusterCas(_ profileId: String, _ endpoints: [DiscoveredEndpoint]) async throws -> [DiscoveredCaView] {
        try await call("discover_cluster_cas_cmd", .init(("profile_id", profileId), ("endpoints", endpoints)))
    }
    func trustCa(_ profileId: String, _ secretRef: String) async throws -> TrustedCa {
        try await call("trust_ca_cmd", .init(("profile_id", profileId), ("secret_ref", secretRef)))
    }
    func replaceCa(_ profileId: String, _ secretRef: String) async throws -> TrustedCa {
        try await call("replace_ca_cmd", .init(("profile_id", profileId), ("secret_ref", secretRef)))
    }
    func removeCa(_ profileId: String, _ secretRef: String) async throws {
        try await callVoid("remove_ca_cmd", .init(("profile_id", profileId), ("secret_ref", secretRef)))
    }

    // MARK: inventory

    func discoverInventory(_ demo: Bool) async throws -> Inventory { try await call("discover_inventory", .init(("demo", demo))) }
    func createProfileFromEnvironment(_ environment: String) async throws -> EnvironmentProfileResult {
        try await call("create_profile_from_environment", .init(("environment", environment)))
    }

    // MARK: service login (ADR-0014: only from an explicit user gesture)

    func endpointLoginOptions(_ profileId: String) async throws -> [EndpointLoginOption] {
        try await call("endpoint_login_options", .init(("profile_id", profileId)))
    }
    func checkEndpointLogin(_ profileId: String, _ endpointId: String) async throws -> EndpointLoginOption {
        try await call("check_endpoint_login", .init(("profile_id", profileId), ("endpoint_id", endpointId)))
    }
    func revealEndpointLogin(_ profileId: String, _ endpointId: String) async throws -> RevealedEndpointLogin {
        try await call("reveal_endpoint_login", .init(("profile_id", profileId), ("endpoint_id", endpointId)))
    }
    func clipboardChangeCount() async throws -> Int { try await call("clipboard_change_count") }
    func clearClipboardIfChangeCount(_ expected: Int) async throws -> Bool {
        try await call("clear_clipboard_if_change_count", .init(("expected", expected)))
    }

    // MARK: app

    func getAppInfo() async throws -> AppInfo { try await call("get_app_info") }
    /// ADR-0013. Never throws for network problems; those come back as `.failed`.
    func checkForUpdate() async throws -> UpdateResult { try await call("check_for_update") }
    func openUpdateRelease(url: String) async throws { try await callVoid("open_update_release", .init(("url", url))) }
}
