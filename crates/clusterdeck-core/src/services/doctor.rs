//! Connection Doctor (ADR-0017): a bounded, read-only diagnosis of each hop between this Mac and
//! a profile's cluster. Fixes are hints naming existing commands; nothing here applies one. No
//! detail ever carries a password, key, token or kubeconfig content (D3).

use std::net::Ipv4Addr;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use crate::services::config::{AuthMode, HostMapping, Profile};
use crate::services::inventory::identity::is_loopback_address;
use crate::services::kubeconfig;
use crate::services::local_dns::manager::{self, ManagerEnv};
use crate::services::local_runtime::{self, EndpointRefresh};
use crate::services::local_runtime_lifecycle::LocalRuntimeProvider;
use crate::services::paths::ClusterDeckPaths;
use crate::services::process::{CommandLimits, CommandOutput, CommandRunner};
use crate::services::tunnel::TunnelManager;
use crate::services::{
    hosts_file, k8s_endpoints, resolver_files, ssh, ssh_config, validate, verify,
};

// Worst case is VM + the slowest of the concurrent chains: 15s + 29s = 44s (contract: <= 45s).
// SSH_TIMEOUT applies to each host probe (they run concurrently), so one hung host does not hide
// what the others answered.
const VM_TIMEOUT: Duration = Duration::from_secs(15);
const SSH_TIMEOUT: Duration = Duration::from_secs(29);
const API_TIMEOUT: Duration = Duration::from_secs(29);
const DNS_TIMEOUT: Duration = Duration::from_secs(10);
const VAGRANT_STATUS_TIMEOUT: Duration = Duration::from_secs(10);
/// Per kubectl/curl process, so a hung kubectl still leaves time for the curl fallback.
const API_CLIENT_TIMEOUT: Duration = Duration::from_secs(12);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HopName {
    Vm,
    Ssh,
    Kubeconfig,
    Api,
    Dns,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HopStatus {
    Ok,
    Warn,
    Fail,
    Skipped,
}

/// The contract's action ids; the shell maps each to an existing API call. `rescan_endpoints` is
/// part of the contract but no current check selects it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FixAction {
    Connect,
    StartVm,
    GenerateAliases,
    FetchKubeconfig,
    RescanEndpoints,
    SyncHosts,
    ApproveDns,
    Bootstrap,
    OpenLocalNetworkSettings,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DoctorFix {
    pub action: FixAction,
    pub label: String,
    pub confirm: bool,
}

impl From<FixAction> for DoctorFix {
    fn from(action: FixAction) -> Self {
        let (label, confirm) = match action {
            FixAction::Connect => ("Reconnect", false),
            FixAction::StartVm => ("Start VM", true),
            FixAction::GenerateAliases => ("Regenerate SSH aliases", false),
            FixAction::FetchKubeconfig => ("Fetch kubeconfig", false),
            FixAction::RescanEndpoints => ("Rescan endpoints", false),
            FixAction::SyncHosts => ("Sync hosts file", true),
            FixAction::ApproveDns => ("Approve local DNS", true),
            FixAction::Bootstrap => ("Set up SSH key", true),
            FixAction::OpenLocalNetworkSettings => ("Open Local Network settings", false),
        };
        Self {
            action,
            label: label.to_string(),
            confirm,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DoctorHop {
    pub hop: HopName,
    pub status: HopStatus,
    pub summary: String,
    pub detail: Option<String>,
    pub fixes: Vec<DoctorFix>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DoctorReport {
    pub profile_id: String,
    pub generated_at: String,
    pub hops: Vec<DoctorHop>,
}

pub struct DoctorDeps<'a> {
    pub runner: &'a dyn CommandRunner,
    pub paths: &'a ClusterDeckPaths,
    pub tunnels: &'a TunnelManager,
    /// `~/.ssh/config` in production.
    pub ssh_config_path: &'a Path,
    /// `/etc/hosts` in production.
    pub hosts_path: &'a Path,
    /// `None` when the local DNS environment cannot be resolved.
    pub dns: Option<&'a ManagerEnv<'a>>,
}

fn hop(name: HopName, status: HopStatus, summary: impl Into<String>) -> DoctorHop {
    DoctorHop {
        hop: name,
        status,
        summary: summary.into(),
        detail: None,
        fixes: Vec::new(),
    }
}

impl DoctorHop {
    fn detail(mut self, lines: impl Into<String>) -> Self {
        let lines = lines.into();
        self.detail = (!lines.is_empty()).then_some(lines);
        self
    }

    fn fix(mut self, action: FixAction) -> Self {
        self.fixes.push(action.into());
        self
    }
}

async fn bounded(
    name: HopName,
    limit: Duration,
    check: impl std::future::Future<Output = DoctorHop>,
) -> DoctorHop {
    tokio::time::timeout(limit, check)
        .await
        .unwrap_or_else(|_| {
            let summary = format!("Check timed out after {}s", limit.as_secs());
            hop(name, HopStatus::Warn, summary)
        })
}

pub async fn diagnose(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorReport {
    let vm = bounded(HopName::Vm, VM_TIMEOUT, check_vm(deps, profile)).await;
    let vm_down = vm.status == HopStatus::Fail;
    let (ssh_hop, (kube, api), dns) = tokio::join!(
        check_ssh(deps, profile, vm_down),
        async {
            let kube = check_kubeconfig(deps, profile);
            let api = bounded(
                HopName::Api,
                API_TIMEOUT,
                check_api(deps, profile, &kube, vm_down),
            )
            .await;
            (kube, api)
        },
        bounded(HopName::Dns, DNS_TIMEOUT, check_dns(deps, profile)),
    );
    DoctorReport {
        profile_id: profile.id.clone(),
        generated_at: chrono::Utc::now().to_rfc3339(),
        hops: vec![vm, ssh_hop, kube, api, dns],
    }
}

async fn check_vm(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorHop {
    use HopStatus::{Fail, Ok, Warn};
    let name = HopName::Vm;
    let Some(source) = &profile.local_runtime else {
        return check_unbound_vagrant(deps, profile).await;
    };
    // Only this copy is refreshed; the stored profile is never rewritten.
    let mut fresh = profile.clone();
    let outcome = if source.provider == LocalRuntimeProvider::Vagrant {
        if !local_runtime::is_gated_vagrant_project(&source.instance) {
            return hop(name, Warn, "Cannot check the Vagrant project")
                .detail(source.instance.clone());
        }
        local_runtime::refresh_local_runtime_endpoint_detailed(deps.runner, &mut fresh).await
    } else {
        let Some(entry) = local_runtime::find_instance(deps.runner, source).await else {
            let summary = format!("VM '{}' was not found by its runtime", source.instance);
            return hop(name, Warn, summary);
        };
        local_runtime::apply_instance_endpoint(&mut fresh, source, entry)
    };
    match outcome {
        EndpointRefresh::NotRunning(message) => hop(name, Fail, "VM is not running")
            .detail(message)
            .fix(FixAction::StartVm),
        EndpointRefresh::Updated | EndpointRefresh::Unchanged => {
            let changes: Vec<String> = profile
                .hosts
                .iter()
                .zip(&fresh.hosts)
                .filter(|(a, b)| a.address != b.address || a.port != b.port)
                .map(|(a, b)| {
                    format!(
                        "{}: stored {}:{}, current {}:{}",
                        a.name, a.address, a.port, b.address, b.port
                    )
                })
                .collect();
            // An identity-file-only refresh leaves the endpoint as saved.
            if changes.is_empty() {
                return hop(name, Ok, "No stopped VM or endpoint change detected");
            }
            hop(name, Warn, "VM endpoint changed since it was saved")
                .detail(changes.join("\n"))
                .fix(FixAction::Connect)
        }
    }
}

/// A new, empty, owner-only directory, removed on drop. It pins `VAGRANT_CWD` so that no
/// Vagrantfile from the app's working directory is picked up.
struct EmptyDir(PathBuf);

impl EmptyDir {
    fn create() -> Option<Self> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "clusterdeck-vagrant-cwd-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        // `create` fails on an existing path, so a planted directory is never used.
        std::fs::DirBuilder::new().mode(0o700).create(&dir).ok()?;
        Some(Self(dir))
    }
}

impl Drop for EmptyDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir(&self.0);
    }
}

/// A profile without a runtime binding may still point at a stopped Vagrant machine. Only the
/// `global-status` cache and the project's files are read (no Vagrantfile evaluation). A warning,
/// not a failure: the address match is a heuristic, so SSH and API are still checked.
async fn check_unbound_vagrant(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorHop {
    let skipped = || hop(HopName::Vm, HopStatus::Skipped, "Not a local VM profile");
    // Vagrant private networks are RFC1918; no other profile is worth a `vagrant` process.
    let private = |address: &str| address.parse::<Ipv4Addr>().is_ok_and(|ip| ip.is_private());
    if !profile.hosts.iter().any(|h| private(&h.address)) {
        return skipped();
    }
    let Some(cwd) = EmptyDir::create() else {
        return skipped();
    };
    let env = [("VAGRANT_CWD".to_string(), cwd.0.display().to_string())];
    let args = ["global-status".to_string()];
    let limits = CommandLimits {
        timeout: VAGRANT_STATUS_TIMEOUT,
        ..CommandLimits::default()
    };
    let run = deps
        .runner
        .run_bounded_with_env("vagrant", &args, &env, limits);
    let Result::Ok(Result::Ok(output)) = tokio::time::timeout(VAGRANT_STATUS_TIMEOUT, run).await
    else {
        return skipped();
    };
    if !output.success {
        return skipped();
    }
    let mut matching = Vec::new();
    for e in local_runtime::parse_vagrant_global_status(&output.stdout) {
        let (ip, _) = local_runtime::static_vagrant_info_blocking(&e.directory, &e.name).await;
        if ip
            .filter(|ip| !is_loopback_address(ip))
            .is_some_and(|ip| profile.hosts.iter().any(|h| h.address == ip))
        {
            matching.push(e);
        }
    }
    // Several projects can reuse one address: a running one answers for it.
    let running = |state: &str| state.eq_ignore_ascii_case("running");
    let Some(machine) = matching.first() else {
        return skipped();
    };
    if matching.iter().any(|e| running(&e.state)) {
        return skipped();
    }
    let machine = local_runtime::vagrant_instance_name(&machine.directory, &machine.name);
    let summary = format!("Vagrant machine {machine} is not running");
    hop(HopName::Vm, HopStatus::Warn, summary)
        .detail("Re-detect this cluster in the editor to bind it to the Vagrant project")
}

/// Why `ssh <alias>` would not work as generated, or `None`.
fn alias_problem(deps: &DoctorDeps<'_>, profile: &Profile) -> Option<&'static str> {
    let conf = std::fs::read_to_string(deps.paths.ssh_conf(&profile.id)).unwrap_or_default();
    if conf.is_empty() {
        return Some("SSH alias config is missing");
    }
    if conf != ssh_config::render_profile_config(profile) {
        return Some("SSH alias config is out of date");
    }
    let include = format!("Include {}/*.conf", deps.paths.ssh_dir().display());
    let user_config = std::fs::read_to_string(deps.ssh_config_path).unwrap_or_default();
    (!user_config.lines().any(|line| line.trim() == include))
        .then_some("~/.ssh/config does not include the ClusterDeck aliases")
}

async fn check_ssh(deps: &DoctorDeps<'_>, profile: &Profile, vm_down: bool) -> DoctorHop {
    use HopStatus::{Fail, Ok, Skipped, Warn};
    let name = HopName::Ssh;
    if vm_down {
        return hop(name, Skipped, "VM is not running");
    }
    let bastion = profile.bastion.as_ref();
    let probes = futures::future::join_all(
        profile
            .hosts
            .iter()
            .filter(|h| h.auth == AuthMode::Key)
            .map(|h| async move {
                tokio::time::timeout(SSH_TIMEOUT, ssh::probe_key_auth(deps.runner, h, bastion))
                    .await
                    .unwrap_or_else(|_| ssh::ProbeResult {
                        host: h.name.clone(),
                        reachable: false,
                        detail: format!("timed out after {}s", SSH_TIMEOUT.as_secs()),
                    })
            }),
    )
    .await;

    let mut lines: Vec<String> = probes
        .iter()
        .map(|p| {
            if p.reachable {
                format!("{}: reachable", p.host)
            } else {
                format!("{}: {}", p.host, p.detail)
            }
        })
        .collect();
    lines.extend(
        profile
            .hosts
            .iter()
            .filter(|h| h.auth == AuthMode::Password)
            .map(|h| format!("{}: skipped (password authentication)", h.name)),
    );

    let failed: Vec<_> = probes.iter().filter(|p| !p.reachable).collect();
    let aliases = alias_problem(deps, profile);
    lines.extend(aliases.map(str::to_string));

    let (status, summary) = if !failed.is_empty() {
        let status = if failed.len() == probes.len() {
            Fail
        } else {
            Warn
        };
        let summary = format!(
            "{} of {} key-auth hosts unreachable",
            failed.len(),
            probes.len()
        );
        (status, summary)
    } else if let Some(problem) = aliases {
        (Warn, problem.to_string())
    } else if probes.is_empty() {
        (Skipped, "Password-auth hosts cannot be probed".to_string())
    } else {
        (
            Ok,
            format!("All key-auth hosts reachable ({})", probes.len()),
        )
    };

    let mut result = hop(name, status, summary).detail(lines.join("\n"));
    if failed.iter().any(|p| ssh::is_auth_failure_error(&p.detail)) {
        result = result.fix(FixAction::Bootstrap);
    } else if !failed.is_empty() {
        result = result.fix(FixAction::Connect);
    }
    if aliases.is_some() {
        result = result.fix(FixAction::GenerateAliases);
    }
    result
}

fn check_kubeconfig(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorHop {
    use HopStatus::{Fail, Ok, Skipped};
    let name = HopName::Kubeconfig;
    let Some(source) = &profile.kubeconfig else {
        return hop(name, Skipped, "No kubeconfig configured");
    };
    if !profile.hosts.iter().any(|h| h.name == source.control_plane) {
        let summary = format!(
            "Control plane host '{}' is not in the profile hosts",
            source.control_plane
        );
        return hop(name, Fail, summary);
    }
    if !validate::is_safe_profile_id(&profile.id) {
        return hop(name, Fail, "Invalid profile id");
    }
    let Result::Ok(raw) = std::fs::read_to_string(deps.paths.kubeconfig_file(&profile.id)) else {
        return hop(name, Fail, "Kubeconfig has not been fetched").fix(FixAction::FetchKubeconfig);
    };
    match kubeconfig::validate_fetched_kubeconfig(&raw) {
        Result::Ok(()) => hop(name, Ok, "Kubeconfig is present and valid"),
        Err(reason) => hop(name, Fail, "Kubeconfig is not usable")
            .detail(reason)
            .fix(FixAction::FetchKubeconfig),
    }
}

/// Applies `API_CLIENT_TIMEOUT` to the verify path, which otherwise runs kubectl unbounded.
struct BoundedRunner<'a>(&'a dyn CommandRunner);

#[async_trait]
impl CommandRunner for BoundedRunner<'_> {
    async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
        let limits = CommandLimits {
            timeout: API_CLIENT_TIMEOUT,
            max_output_bytes: 8 * 1024 * 1024,
        };
        tokio::time::timeout(API_CLIENT_TIMEOUT, self.0.run_bounded(bin, args, limits))
            .await
            .unwrap_or_else(|_| Err("command timed out".to_string()))
    }

    async fn run_with_env(
        &self,
        bin: &str,
        args: &[String],
        env: &[(String, String)],
    ) -> Result<CommandOutput, String> {
        let limits = CommandLimits {
            timeout: API_CLIENT_TIMEOUT,
            max_output_bytes: 8 * 1024 * 1024,
        };
        self.run_bounded_with_env(bin, args, env, limits).await
    }

    async fn run_bounded_with_env(
        &self,
        bin: &str,
        args: &[String],
        env: &[(String, String)],
        mut limits: CommandLimits,
    ) -> Result<CommandOutput, String> {
        limits.timeout = limits.timeout.min(API_CLIENT_TIMEOUT);
        let timeout = limits.timeout;
        tokio::time::timeout(timeout, self.0.run_bounded_with_env(bin, args, env, limits))
            .await
            .unwrap_or_else(|_| Err("command timed out".to_string()))
    }
}

/// Whether the stored kubeconfig reaches the API through the app-managed bastion tunnel.
fn uses_tunnel(kubeconfig_path: &Path) -> bool {
    let server = std::fs::read_to_string(kubeconfig_path)
        .ok()
        .and_then(|raw| serde_yaml::from_str::<serde_yaml::Value>(&raw).ok())
        .and_then(|v| k8s_endpoints::pin_current_context(v).ok())
        .and_then(|v| {
            let server = v.get("clusters")?.get(0)?.get("cluster")?.get("server")?;
            server.as_str().map(str::to_string)
        });
    server
        .and_then(|s| kubeconfig::extract_url_host(&s))
        .is_some_and(|host| host == "127.0.0.1")
}

async fn check_api(
    deps: &DoctorDeps<'_>,
    profile: &Profile,
    kube: &DoctorHop,
    vm_down: bool,
) -> DoctorHop {
    use HopStatus::{Fail, Ok, Skipped, Warn};
    let name = HopName::Api;
    if vm_down {
        return hop(name, Skipped, "VM is not running");
    }
    if kube.status != HopStatus::Ok {
        return hop(name, Skipped, "Needs a usable kubeconfig");
    }
    let path = deps.paths.kubeconfig_file(&profile.id);
    // A tunnel is never started here: that would spawn ssh and retarget the kubeconfig.
    if profile.bastion.is_some()
        && uses_tunnel(&path)
        && deps.tunnels.live_target(&profile.id).await.is_none()
    {
        return hop(name, Fail, "API tunnel is not running").fix(FixAction::Connect);
    }
    let context = kubeconfig::read_current_context(&path).unwrap_or_else(|| profile.id.clone());
    let runner = BoundedRunner(deps.runner);
    let (result, error, kubectl_error) =
        verify::verify_cluster_clients(&runner, &path, &context).await;

    if let Some(stderr) = kubectl_error {
        return hop(name, Warn, "API answers curl but kubectl fails")
            .detail(format!(
                "kubectl: {stderr}\nmacOS Local Network Privacy may be blocking kubectl; allow \
                 ClusterDeck under Privacy & Security > Local Network."
            ))
            .fix(FixAction::OpenLocalNetworkSettings);
    }
    if result.kubernetes {
        let nodes = result.node_count.unwrap_or(0);
        return hop(
            name,
            Ok,
            format!("Kubernetes API reachable ({nodes} nodes)"),
        );
    }
    let error = error.unwrap_or_default();
    let stale_credentials = ["Unauthorized", "x509", "certificate"]
        .iter()
        .any(|s| error.contains(s));
    let mut failed = hop(name, Fail, "Kubernetes API is not reachable")
        .detail(error)
        .fix(FixAction::Connect);
    if stale_credentials {
        failed = failed.fix(FixAction::FetchKubeconfig);
    }
    failed
}

async fn check_dns(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorHop {
    match profile.host_mapping {
        HostMapping::Off => hop(HopName::Dns, HopStatus::Skipped, "Name mapping is off"),
        HostMapping::Hosts => check_hosts_block(deps, profile),
        HostMapping::LocalDns => check_local_dns(deps, profile).await,
    }
}

fn check_hosts_block(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorHop {
    use HopStatus::{Fail, Ok, Warn};
    let name = HopName::Dns;
    let content = match std::fs::read_to_string(deps.hosts_path) {
        Result::Ok(content) => content,
        Err(e) => return hop(name, Warn, "Cannot read the hosts file").detail(e.to_string()),
    };
    let Some(entries) = hosts_file::get_profile_hosts_block(&content, &profile.id) else {
        return hop(name, Fail, "Hosts file has no block for this profile")
            .fix(FixAction::SyncHosts);
    };
    if entries.is_empty() {
        return hop(name, Warn, "Hosts file block has no entries").fix(FixAction::SyncHosts);
    }
    let conflicts = hosts_file::find_hostname_conflicts(&content, &profile.id);
    if !conflicts.is_empty() {
        let summary = format!("{} hostname conflicts in the hosts file", conflicts.len());
        return hop(name, Warn, summary).fix(FixAction::SyncHosts);
    }
    let summary = format!("Hosts file block has {} entries", entries.len());
    hop(name, Ok, summary)
}

async fn check_local_dns(deps: &DoctorDeps<'_>, profile: &Profile) -> DoctorHop {
    use HopStatus::{Fail, Ok, Warn};
    let name = HopName::Dns;
    let Some(env) = deps.dns else {
        return hop(name, Warn, "Cannot inspect local DNS on this system");
    };
    if profile.approved_dns_zones.is_empty() {
        return hop(name, Warn, "No local DNS zone is approved").fix(FixAction::ApproveDns);
    }
    let missing: Vec<&str> = profile
        .approved_dns_zones
        .iter()
        .map(String::as_str)
        .filter(|zone| {
            !validate::is_allowed_private_zone(zone)
                || std::fs::read_to_string(env.resolver_dir.join(zone))
                    .ok()
                    .and_then(|c| resolver_files::parse_marker(&c))
                    .is_none_or(|owner| owner != profile.id)
        })
        .collect();
    let serving = manager::startup_ownership_ok(env).await;
    let mut problems = Vec::new();
    if !serving {
        problems.push("The DNS agent is not serving".to_string());
    }
    if !missing.is_empty() {
        problems.push(format!(
            "Resolver files missing for: {}",
            missing.join(", ")
        ));
    }
    if problems.is_empty() {
        return hop(name, Ok, "Local DNS agent and resolver files are in place");
    }
    hop(name, Fail, problems[0].clone())
        .detail(problems.join("\n"))
        .fix(FixAction::ApproveDns)
}

#[cfg(test)]
mod tests;
