use std::path::{Path, PathBuf};
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::services::app_settings::{self, AppKind};
use crate::services::config::{AuthMode, Host, Profile};
use crate::services::k8s_endpoints::DiscoveredEndpoint;
use crate::services::kubeconfig::{CurrentContext, KubeconfigSummary};
use crate::services::paths::ClusterDeckPaths;
use crate::services::process::{CommandRunner, SystemRunner, TerminalCommand};
use crate::services::progress::{self, ConnectProgress, State, Step};
use crate::services::recreate::{self, RecreateNotice};
use crate::services::ssh::{self, BootstrapResult};
use crate::services::ssh_config;
use crate::services::state;
use crate::services::store;
use crate::services::verify::{self, VerificationResult};

#[derive(Debug, Clone, Serialize)]
pub struct HostStageResult {
    pub host: String,
    pub reachable: bool,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ConnectionResult {
    pub hosts: Vec<HostStageResult>,
    pub aliases_written: bool,
    pub kubeconfig: Option<KubeconfigSummary>,
    pub verification: VerificationResult,
    pub endpoints: Vec<DiscoveredEndpoint>,
    pub errors: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SyncHostsResult {
    pub success: bool,
    pub endpoints_count: usize,
    pub hosts_count: usize,
    pub endpoints: Vec<DiscoveredEndpoint>,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    pub conflicts: Vec<crate::services::hosts_file::HostnameConflict>,
    /// Local-DNS (ADR-0011) outcome; empty/false for Hosts profiles.
    #[serde(default)]
    pub dns_conflicts: Vec<crate::commands::local_dns::DnsConflict>,
    #[serde(default)]
    pub skipped_hosts: Vec<crate::commands::local_dns::DnsSkippedHost>,
    #[serde(default)]
    pub dns_prompted: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct HostsFileStatus {
    pub managed_by_profile: bool,
    pub is_synced: bool,
    pub active_entries: Vec<String>,
    pub pending_entries: Vec<String>,
    pub conflicts: Vec<crate::services::hosts_file::HostnameConflict>,
}

pub async fn get_connect_progress(
    profile_id: String,
    since: u32,
) -> Result<ConnectProgress, String> {
    Ok(progress::snapshot(&profile_id, since))
}

/// Reports the outcome of the endpoint resolution every operation starts with.
fn emit_resolved<T>(op: &progress::Operation, result: &Result<T, String>) {
    match result {
        Ok(_) => op.emit(Step::Resolve, State::Ok, "Endpoints resolved"),
        Err(e) => op.emit(Step::Resolve, State::Failed, e.clone()),
    }
}

fn host_label(host: &Host) -> String {
    format!("{} ({}:{})", host.name, host.address, host.port)
}

/// A password host with no password, or behind a bastion (refused by probe_password_auth), is
/// never contacted, so a failed probe proves nothing about it.
fn host_was_checked(profile: &Profile, host: &Host, pwd: Option<&str>) -> bool {
    host.auth == AuthMode::Key || (pwd.is_some() && profile.bastion.is_none())
}

fn all_hosts_checked(profile: &Profile, pwd: Option<&str>) -> bool {
    profile
        .hosts
        .iter()
        .all(|h| host_was_checked(profile, h, pwd))
}

/// Whether the hosts' SSH outcome says anything: something answered, or every host was
/// contacted (the same "unchecked is not down" rule `probe_profile_hosts` follows).
fn connect_status_is_conclusive(profile: &Profile, pwd: Option<&str>, any_reachable: bool) -> bool {
    any_reachable || all_hosts_checked(profile, pwd)
}

/// Fills in `ssh` and persists Connect's status. An inconclusive SSH outcome keeps the cached
/// `ssh` (as `compute_ssh_reachability` does), and the status is then saved only if a kubeconfig
/// was actually verified (`verification.kubeconfig`). A notice carried over from the stored
/// status is copied back into `verification`.
fn settle_connect_status(
    paths: &ClusterDeckPaths,
    profile: &Profile,
    pwd: Option<&str>,
    any_reachable: bool,
    verification: &mut VerificationResult,
) {
    let conclusive = connect_status_is_conclusive(profile, pwd, any_reachable);
    verification.ssh = if conclusive {
        any_reachable
    } else {
        state::get_status(paths, &profile.id)
            .ok()
            .flatten()
            .is_some_and(|c| c.ssh)
    };
    if conclusive || verification.kubeconfig {
        let _ = state::save_status(paths, &profile.id, verification.clone());
    }
    if verification.recreated.is_none() {
        verification.recreated = state::get_status(paths, &profile.id)
            .ok()
            .flatten()
            .and_then(|stored| stored.recreated);
    }
}

fn emit_probe_result(
    op: &progress::Operation,
    host: &Host,
    checked: bool,
    reachable: bool,
    detail: &str,
) {
    let state = match (reachable, checked) {
        (true, _) => State::Ok,
        (false, false) => State::Warn,
        (false, true) => State::Failed,
    };
    op.emit(Step::Ssh, state, format!("{}: {detail}", host_label(host)));
}

const REFRESH_TIMEOUT: Duration = Duration::from_secs(30);

/// Loads a profile and, if it was created from a detected Colima/Lima instance
/// (`Profile.local_runtime`), re-resolves its SSH endpoint against a fresh discovery pass before
/// any SSH-using command relies on it (D4) -- Colima/Lima forward a new SSH port on every VM
/// restart, so the address/port saved at profile-creation time can go stale. A changed endpoint
/// is persisted via `store::upsert_profile` (which re-validates) so it survives past this one
/// call. A profile with no `local_runtime` source is returned unchanged, with no command run.
async fn load_profile_fresh(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile_id: &str,
) -> Result<Profile, String> {
    load_profile_refreshed(runner, paths, profile_id)
        .await
        .map_err(RefreshError::into_message)
        .map(|(profile, _)| profile)
}

/// `load_profile_fresh` for commands whose next step is SSH to the VM: a `local_runtime` VM that
/// is not Running fails fast with a start hint instead of connecting to its stale port (#165).
async fn load_profile_running(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile_id: &str,
) -> Result<Profile, String> {
    match load_profile_refreshed(runner, paths, profile_id)
        .await
        .map_err(RefreshError::into_message)?
    {
        (_, Some(not_running)) => Err(not_running),
        (profile, None) => Ok(profile),
    }
}

/// Only `VmUnresponsive` says anything about the VM; a `Local` failure (profile store, SSH config)
/// must not change the saved status.
enum RefreshError {
    VmUnresponsive(String),
    Local(String),
}

impl RefreshError {
    fn into_message(self) -> String {
        match self {
            Self::VmUnresponsive(message) | Self::Local(message) => message,
        }
    }
}

impl From<String> for RefreshError {
    fn from(message: String) -> Self {
        Self::Local(message)
    }
}

async fn load_profile_refreshed(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile_id: &str,
) -> Result<(Profile, Option<String>), RefreshError> {
    use crate::services::local_runtime::EndpointRefresh;

    let mut profile = store::get_profile(paths, profile_id)?;
    if profile.local_runtime.is_none() {
        return Ok((profile, None));
    }

    let snapshot = profile.clone();
    // Bounded like Discovery itself: a hung colima/limactl must not stall every SSH-using command.
    // W2A-D3: a timeout is an error, never a fallback to the stored port. Reason: that port is
    // likely stale after a VM restart. Cost: a slow limactl blocks the command even when the old
    // port still works. Escape hatch: retry, or raise REFRESH_TIMEOUT.
    let outcome = tokio::time::timeout(
        REFRESH_TIMEOUT,
        crate::services::local_runtime::refresh_local_runtime_endpoint_detailed(
            runner,
            &mut profile,
        ),
    )
    .await
    .map_err(|_| {
        RefreshError::VmUnresponsive(format!(
            "could not re-resolve the VM's SSH endpoint within {}s; is the VM running?",
            REFRESH_TIMEOUT.as_secs()
        ))
    })?;
    match outcome {
        EndpointRefresh::Updated => {
            // Re-acquire the write lock and reload fresh from disk before saving, so concurrent
            // editor saves / CA trust updates are preserved, and deleted profiles are not resurrected.
            let _lock = crate::services::store::ProfileWriteGuard::lock_process().await;
            let mut fresh = store::get_profile(paths, profile_id)?;
            if merge_refreshed_endpoints(&mut fresh, &snapshot, &profile) {
                // `ssh <alias>` reads the generated conf, not profiles.yaml; rewrite only the
                // ClusterDeck-owned file so it never keeps the pre-restart port (#165). Written
                // before the profile so a failure is retried by the next refresh.
                ssh_config::write_profile_config(paths, &fresh).map_err(|e| {
                    format!("the VM's SSH endpoint changed but the SSH config could not be rewritten: {e}")
                })?;
                store::upsert_profile(paths, fresh.clone())?;
            }
            Ok((fresh, None))
        }
        EndpointRefresh::NotRunning(msg) => Ok((profile, Some(msg))),
        EndpointRefresh::Unchanged => Ok((profile, None)),
    }
}

/// Copies onto `fresh` (re-read under the write lock) only the endpoint fields (address/port/
/// identity_file) of hosts whose endpoint the refresh actually changed (`refreshed` vs the
/// pre-detect `snapshot`), leaving every other host and field untouched so a concurrent edit
/// survives. Hosts match by name; a lone host on both sides matches regardless of name (the
/// refresh may have renamed it). If `local_runtime` was removed or changed since detection, the
/// detected endpoint belongs to a different VM, so nothing is copied. Returns whether `fresh` changed.
fn merge_refreshed_endpoints(fresh: &mut Profile, snapshot: &Profile, refreshed: &Profile) -> bool {
    let same_source = match (&fresh.local_runtime, &snapshot.local_runtime) {
        (Some(f), Some(s)) => f.provider == s.provider && f.instance == s.instance,
        _ => false,
    };
    if !same_source {
        return false;
    }
    let single = fresh.hosts.len() == 1 && snapshot.hosts.len() == 1;
    let mut changed = false;
    for (before, after) in snapshot.hosts.iter().zip(&refreshed.hosts) {
        if before.address == after.address
            && before.port == after.port
            && before.identity_file == after.identity_file
        {
            continue;
        }
        let idx = fresh
            .hosts
            .iter()
            .position(|h| h.name == before.name)
            .or_else(|| single.then_some(0));
        if let Some(h) = idx.map(|i| &mut fresh.hosts[i]) {
            h.address = after.address.clone();
            h.port = after.port;
            if after.identity_file.is_some() {
                h.identity_file = after.identity_file.clone();
            }
            changed = true;
        }
    }
    changed
}

/// W2A-D4: a connect/test that cannot reach the VM overwrites the saved status. Reason: the UI and
/// menu bar must never keep showing the last green result. Cost: node count and version from
/// that result are dropped. Escape hatch: the next successful Connect/Verify restores them.
/// A status verified after `since` (the start of this call) is newer evidence and is kept.
fn mark_profile_down(
    paths: &ClusterDeckPaths,
    profile_id: &str,
    since: DateTime<Utc>,
) -> Result<(), String> {
    // Never create status for a profile that does not (or no longer) exist.
    if store::get_profile(paths, profile_id).is_err() {
        return Ok(());
    }
    let verified_since = state::get_status(paths, profile_id)?
        .and_then(|status| status.last_verified)
        .and_then(|at| DateTime::parse_from_rfc3339(&at).ok())
        .is_some_and(|at| at > since);
    if verified_since {
        return Ok(());
    }
    state::save_status(paths, profile_id, down_status())
}

fn down_status() -> VerificationResult {
    VerificationResult {
        ssh: false,
        kubeconfig: false,
        kubernetes: false,
        node_count: None,
        kubernetes_version: None,
        api_endpoint: None,
        last_verified: None,
        recreated: None,
    }
}

/// Keeps `error` as the primary message; a status that could not be saved is appended.
fn fail_and_mark_down(
    paths: &ClusterDeckPaths,
    profile_id: &str,
    since: DateTime<Utc>,
    error: String,
) -> String {
    match mark_profile_down(paths, profile_id, since) {
        Ok(()) => error,
        Err(e) => format!("{error} (also failed to save status: {e})"),
    }
}

/// `load_profile_running` for Connect/Test: a stopped or unresponsive VM is persisted as down.
async fn load_profile_or_mark_down(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile_id: &str,
) -> Result<Profile, String> {
    let since = Utc::now();
    match load_profile_refreshed(runner, paths, profile_id).await {
        Ok((profile, None)) => Ok(profile),
        Ok((_, Some(e))) | Err(RefreshError::VmUnresponsive(e)) => {
            Err(fail_and_mark_down(paths, profile_id, since, e))
        }
        Err(RefreshError::Local(e)) => Err(e),
    }
}

pub async fn probe_profile_hosts(
    profile_id: String,
    password: Option<String>,
) -> Result<Vec<HostStageResult>, String> {
    let paths = ClusterDeckPaths::resolve()?;
    probe_profile_hosts_with_deps(&SystemRunner, &paths, &profile_id, password.as_deref()).await
}

async fn probe_profile_hosts_with_deps(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile_id: &str,
    pwd: Option<&str>,
) -> Result<Vec<HostStageResult>, String> {
    let since = Utc::now();
    let op = progress::begin(profile_id);
    op.emit(Step::Resolve, State::Running, "Resolving endpoints…");
    let loaded = load_profile_or_mark_down(runner, paths, profile_id).await;
    emit_resolved(&op, &loaded);
    let profile = loaded?;

    let host_futures = profile.hosts.iter().map(|host| async {
        op.emit(
            Step::Ssh,
            State::Running,
            format!("SSH to {}…", host_label(host)),
        );
        let probe = ssh::probe_with_retry(
            runner,
            host,
            profile.bastion.as_ref(),
            1,
            Duration::from_secs(1),
            pwd,
        )
        .await;
        emit_probe_result(
            &op,
            host,
            host_was_checked(&profile, host, pwd),
            probe.reachable,
            &probe.detail,
        );
        HostStageResult {
            host: host.name.clone(),
            reachable: probe.reachable,
            detail: probe.detail,
        }
    });

    let results = futures::future::join_all(host_futures).await;
    if all_hosts_checked(&profile, pwd)
        && !results.is_empty()
        && results.iter().all(|r| !r.reachable)
    {
        mark_profile_down(paths, profile_id, since)?;
    }
    Ok(results)
}

// Split out of `bootstrap_profile` so the password-mode-host skip can be unit tested against a
// FakeRunner, the same way commands/profiles.rs's save_profile_with_paths is -- the public
// command itself hardcodes SystemRunner/ClusterDeckPaths::resolve(), which a test should not
// invoke for real.
async fn bootstrap_profile_hosts(
    runner: &dyn CommandRunner,
    profile: &Profile,
    password: &str,
) -> Vec<BootstrapResult> {
    let mut results = Vec::new();
    for host in &profile.hosts {
        // Bootstrap deploys a public key via a one-time password; that's meaningless for a host
        // permanently configured for password auth (it already has a working, ongoing auth
        // method), so skip it rather than pointlessly deploying an unused key. Same rule as
        // connect_profile's bootstrap-to-key fallback.
        if host.auth != AuthMode::Key {
            results.push(BootstrapResult {
                host: host.name.clone(),
                key_deployed: false,
                verified: false,
                detail: "skipped: host uses password authentication".to_string(),
            });
            continue;
        }
        let boot = ssh::bootstrap_host(
            runner,
            host,
            profile.bastion.as_ref(),
            password,
            profile.bootstrap.retries,
            Duration::from_secs(profile.bootstrap.retry_delay_secs),
        )
        .await;
        results.push(boot);
    }
    results
}

pub async fn bootstrap_profile(
    profile_id: String,
    password: String,
) -> Result<Vec<BootstrapResult>, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    let profile = load_profile_fresh(&runner, &paths, &profile_id).await?;

    Ok(bootstrap_profile_hosts(&runner, &profile, &password).await)
}

pub async fn generate_aliases(profile_id: String) -> Result<(), String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    let profile = load_profile_fresh(&runner, &paths, &profile_id).await?;

    ssh_config::write_profile_config(&paths, &profile)?;
    let home = std::env::var("HOME").map_err(|e| e.to_string())?;
    let home_ssh_config = PathBuf::from(home).join(".ssh").join("config");
    ssh_config::ensure_ssh_include(&home_ssh_config, &paths)?;
    Ok(())
}

pub async fn fetch_kubeconfig(
    profile_id: String,
    password: Option<String>,
) -> Result<KubeconfigSummary, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    let op = progress::begin(&profile_id);
    op.emit(Step::Resolve, State::Running, "Resolving endpoints…");
    let loaded = load_profile_fresh(&runner, &paths, &profile_id).await;
    emit_resolved(&op, &loaded);
    let profile = loaded?;

    op.emit(Step::Kubeconfig, State::Running, "Fetching kubeconfig…");
    let fetched = crate::services::kubeconfig::fetch_and_store(
        &runner,
        &paths,
        &profile,
        password.as_deref(),
    )
    .await;
    emit_fetched(&op, &fetched);
    fetched
}

fn emit_fetched(op: &progress::Operation, fetched: &Result<KubeconfigSummary, String>) {
    match fetched {
        Ok(summary) => match &summary.tunnel_error {
            Some(e) => op.emit(Step::Kubeconfig, State::Warn, e.clone()),
            None => op.emit(Step::Kubeconfig, State::Ok, "Kubeconfig fetched"),
        },
        Err(e) => op.emit(
            Step::Kubeconfig,
            State::Failed,
            format!("kubeconfig fetch failed: {e}"),
        ),
    }
}

fn resolve_verify_context(profile: &Profile, kubeconfig_path: &Path) -> String {
    if let Some(ctx) = crate::services::kubeconfig::read_current_context(kubeconfig_path) {
        return ctx;
    }
    if let Some(kc) = &profile.kubeconfig {
        if !kc.context.is_empty() {
            return kc.context.clone();
        }
    }
    profile.id.clone()
}

fn has_kubeconfig_to_verify(profile: &Profile, fetched: bool, path: &Path) -> bool {
    if profile.kubeconfig.is_some() {
        fetched
    } else {
        path.exists()
    }
}

// No password parameter on this command: it's a read-only/polling status check, so
// password-auth hosts can't be probed here. Only probe key-auth hosts; if the profile has none
// (all hosts are password-mode), keep whatever a prior Connect/Test Connection call (which do
// take a password) last verified instead of overwriting it with a false "unreachable" just
// because this command has nothing it can check. Split out for unit testing (same rationale as
// bootstrap_profile_hosts above).
async fn compute_ssh_reachability(
    runner: &dyn CommandRunner,
    profile: &Profile,
    cached_ssh: bool,
    op: &progress::Operation,
) -> bool {
    let key_hosts: Vec<_> = profile
        .hosts
        .iter()
        .filter(|h| h.auth == AuthMode::Key)
        .collect();

    if key_hosts.is_empty() {
        return cached_ssh;
    }

    for host in key_hosts {
        op.emit(
            Step::Ssh,
            State::Running,
            format!("SSH to {}…", host_label(host)),
        );
        let probe = ssh::probe_with_retry(
            runner,
            host,
            profile.bastion.as_ref(),
            1,
            Duration::from_secs(1),
            None,
        )
        .await;
        emit_probe_result(op, host, true, probe.reachable, &probe.detail);
        if probe.reachable {
            return true;
        }
    }
    false
}

/// Re-merges the profile kubeconfig into `~/.kube/config` only if the profile is already
/// merged there. Returns the error message on failure.
async fn auto_merge_if_present(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile: &Profile,
    context: CurrentContext,
) -> Option<String> {
    if !crate::services::kubeconfig::is_profile_present_in_user_config(&profile.id) {
        return None;
    }
    crate::services::kubeconfig::merge_profile_kubeconfig_to_user_config(
        runner, paths, profile, false, context,
    )
    .await
    .err()
    .map(|e| format!("automatic ~/.kube/config update failed: {e}"))
}

/// Issue #116: after a successful tunnel restore/verify that reported no port change, the
/// retarget may still have happened on an earlier run whose `~/.kube/config` merge failed or never
/// ran. Re-merges (only this profile's entries, never the whole file) when the user config holds
/// this profile's cluster with a server that differs from the stored kubeconfig's.
async fn reconcile_user_kubeconfig(paths: &ClusterDeckPaths, profile: &Profile) -> Option<String> {
    let user_path = crate::services::kubeconfig::resolve_user_kubeconfig_path().ok()?;
    let bak_dir = crate::services::kubeconfig::resolve_user_kube_bak_dir().ok()?;
    reconcile_user_kubeconfig_at(paths, profile, &user_path, &bak_dir).await
}

/// Path-injected body of [`reconcile_user_kubeconfig`] so tests never touch the real `$HOME`.
async fn reconcile_user_kubeconfig_at(
    paths: &ClusterDeckPaths,
    profile: &Profile,
    user_path: &Path,
    bak_dir: &Path,
) -> Option<String> {
    match crate::services::kubeconfig::user_config_server_is_stale(
        user_path,
        &paths.kubeconfig_file(&profile.id),
    ) {
        Ok(true) => {}
        Ok(false) => return None,
        Err(e) => return Some(format!("cannot check ~/.kube/config: {e}")),
    }
    crate::services::kubeconfig::merge_profile_kubeconfig_to_file(
        paths,
        &profile.id,
        user_path,
        Some(bak_dir),
        false,
        CurrentContext::Preserve,
    )
    .await
    .err()
    .map(|e| format!("automatic ~/.kube/config update failed: {e}"))
}

/// Brings the API tunnel of a bastion profile up for verification, from the live tunnel's target
/// or the persisted one, and points the stored kubeconfig at its port. `Ok(true)` when the
/// kubeconfig's port changed (the preferred port was taken after a restart).
async fn ensure_verify_tunnel(
    tunnels: &crate::services::tunnel::TunnelManager,
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile: &Profile,
    kubeconfig_path: &Path,
) -> Result<bool, String> {
    let target = match tunnels.live_target(&profile.id).await {
        Some(t) => t,
        None => state::get_tunnel_target(paths, &profile.id)?.ok_or_else(|| {
            "no API tunnel target recorded; reconnect to re-establish the API tunnel".to_string()
        })?,
    };
    // ADR-0009 Security: never (re)start a tunnel for a stored kubeconfig that would not be
    // pointed at it -- fail closed when the file cannot be read.
    let raw = std::fs::read_to_string(kubeconfig_path)
        .map_err(|e| format!("API tunnel refused: cannot read kubeconfig: {e}"))?;
    if let Some(reason) = crate::services::kubeconfig::tunnel_refusal_for_yaml(&raw) {
        return Err(reason.to_string());
    }
    let port = tunnels
        .ensure_tunnel(runner, paths, profile, &target.host, target.port)
        .await
        .map_err(|e| format!("API tunnel failed: {e}"))?;
    // A concurrent Connect may have replaced the file with a refused (direct) kubeconfig while
    // the tunnel was starting; re-check so the tunnel and its target don't outlive it.
    let still_allowed = std::fs::read_to_string(kubeconfig_path)
        .ok()
        .is_some_and(|raw| crate::services::kubeconfig::tunnel_refusal_for_yaml(&raw).is_none());
    if !still_allowed {
        tunnels.retire(paths, &profile.id).await;
        return Err("API tunnel refused: kubeconfig changed while the tunnel was starting".into());
    }
    crate::services::kubeconfig::retarget_tunnel_port(kubeconfig_path, port)
}

/// Issue #111: tunnels die with the app (ADR-0009), so after a restart every bastion profile
/// that had one would sit at `connection refused` until it is individually verified. Re-opens
/// each such profile's tunnel through the same guarded path Verify uses; a profile with no
/// persisted target, no kubeconfig on disk, or no bastion is left alone. One profile's failure
/// never stops the others. When the tunnel came back on a different port the merged
/// `~/.kube/config` is refreshed, as `verify_profile` does -- a later Verify would see the
/// kubeconfig already retargeted and skip the merge.
pub async fn restore_tunnels(
    tunnels: &crate::services::tunnel::TunnelManager,
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
) -> Vec<(String, Result<bool, String>)> {
    // A missing profiles.yaml loads as empty; an Err is a real read/parse failure.
    let profiles = match store::load_profiles(paths) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("[ClusterDeck] tunnel restore skipped: cannot load profiles: {e}");
            return Vec::new();
        }
    };
    let mut results = Vec::new();
    for profile in profiles {
        if tunnels.is_shutting_down() {
            break;
        }
        let kubeconfig_path = paths.kubeconfig_file(&profile.id);
        if profile.bastion.is_none() || profile.kubeconfig.is_none() || !kubeconfig_path.exists() {
            continue;
        }
        // A missing state.json or entry is "no tunnel"; an unreadable one is logged, not hidden.
        match state::get_tunnel_target(paths, &profile.id) {
            Ok(Some(_)) => {}
            Ok(None) => continue,
            Err(e) => {
                eprintln!(
                    "[ClusterDeck] tunnel restore skipped for '{}': cannot read state: {e}",
                    profile.id
                );
                continue;
            }
        }
        let outcome =
            ensure_verify_tunnel(tunnels, runner, paths, &profile, &kubeconfig_path).await;
        // Merge per profile, not after the loop: the kubeconfig is already retargeted, so if the
        // app quits mid-restore a later run sees `Ok(false)` and would never merge this one.
        let merge_err = match outcome {
            Ok(true) => {
                auto_merge_if_present(runner, paths, &profile, CurrentContext::Preserve).await
            }
            // #116: an earlier retarget's merge may have failed; compare instead of trusting it.
            Ok(false) => reconcile_user_kubeconfig(paths, &profile).await,
            Err(_) => None,
        };
        if let Some(e) = merge_err {
            eprintln!("profile '{}': {e}", profile.id);
        }
        results.push((profile.id, outcome));
    }
    results
}

/// A stopped VM verifies as down (`Ok(Err(status))`) without probing its stale port; a failed
/// refresh is an error. A stopped or unresponsive VM is persisted; a local failure is not.
async fn load_profile_for_verify(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile_id: &str,
) -> Result<Result<Profile, VerificationResult>, String> {
    let since = Utc::now();
    let (profile, not_running) = load_profile_refreshed(runner, paths, profile_id)
        .await
        .map_err(|e| match e {
            RefreshError::VmUnresponsive(e) => fail_and_mark_down(paths, profile_id, since, e),
            RefreshError::Local(e) => e,
        })?;
    if let Some(reason) = not_running {
        eprintln!("profile '{profile_id}': {reason}");
        mark_profile_down(paths, profile_id, since)?;
        return Ok(Err(down_status()));
    }
    Ok(Ok(profile))
}

pub async fn verify_profile(profile_id: String) -> Result<VerificationResult, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    let op = progress::begin(&profile_id);
    op.emit(Step::Resolve, State::Running, "Resolving endpoints…");
    let profile = match load_profile_for_verify(&runner, &paths, &profile_id).await {
        Ok(Ok(profile)) => profile,
        Ok(Err(down)) => {
            op.emit(Step::Resolve, State::Failed, "VM is not running");
            return Ok(down);
        }
        Err(e) => {
            op.emit(Step::Resolve, State::Failed, e.clone());
            return Err(e);
        }
    };
    op.emit(Step::Resolve, State::Ok, "Endpoints resolved");
    op.emit(Step::Verify, State::Running, "Verifying cluster access…");

    let kubeconfig_path = paths.kubeconfig_file(&profile_id);

    // ADR-0009 D5b: the tunnel dies with the app, so a bastion profile verified after a restart
    // must bring it back up first. A failure must not abort verification (SSH reachability and
    // the saved status still matter); VerificationResult has no detail field, so the reason is
    // logged and verification then fails on its own as it did before tunnels existed.
    if profile.bastion.is_some() && profile.kubeconfig.is_some() && kubeconfig_path.exists() {
        match ensure_verify_tunnel(
            crate::services::tunnel::global(),
            &runner,
            &paths,
            &profile,
            &kubeconfig_path,
        )
        .await
        {
            Ok(true) => {
                if let Some(e) =
                    auto_merge_if_present(&runner, &paths, &profile, CurrentContext::Preserve).await
                {
                    eprintln!("profile '{profile_id}': {e}");
                }
            }
            Ok(false) => {
                if let Some(e) = reconcile_user_kubeconfig(&paths, &profile).await {
                    eprintln!("profile '{profile_id}': {e}");
                }
            }
            Err(e) => {
                op.emit(Step::Verify, State::Warn, e.clone());
                eprintln!("profile '{profile_id}': {e}");
            }
        }
    }

    let target_context = resolve_verify_context(&profile, &kubeconfig_path);
    let (mut result, verify_err) = if kubeconfig_path.exists() {
        verify::verify_cluster_detailed(&runner, &kubeconfig_path, &target_context).await
    } else {
        (down_status(), Some("no kubeconfig to verify".to_string()))
    };
    emit_verified(&op, &result, verify_err.as_deref());

    result.kubeconfig = kubeconfig_path.exists();

    let cached_ssh = state::get_status(&paths, &profile_id)
        .ok()
        .flatten()
        .map(|c| c.ssh)
        .unwrap_or(false);
    result.ssh = compute_ssh_reachability(&runner, &profile, cached_ssh, &op).await;

    state::save_status(&paths, &profile_id, result.clone())?;
    Ok(result)
}

fn emit_verified(op: &progress::Operation, result: &VerificationResult, error: Option<&str>) {
    if result.kubernetes {
        let message = match result.node_count {
            Some(n) => format!("Kubernetes API reachable ({n} nodes)"),
            None => "Kubernetes API reachable".to_string(),
        };
        op.emit(Step::Verify, State::Ok, message);
    } else {
        op.emit(
            Step::Verify,
            State::Failed,
            error.unwrap_or("kubernetes verification failed"),
        );
    }
}

pub async fn get_profile_status(profile_id: String) -> Result<Option<VerificationResult>, String> {
    let paths = ClusterDeckPaths::resolve()?;
    state::get_status(&paths, &profile_id)
}

pub async fn connect_profile(
    profile_id: String,
    bootstrap_password: Option<String>,
    password: Option<String>,
) -> Result<ConnectionResult, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let home_ssh_config = std::env::var("HOME")
        .map(|home| PathBuf::from(home).join(".ssh").join("config"))
        .map_err(|e| format!("HOME environment variable not set: {e}"));
    let deps = ConnectDeps {
        runner: &SystemRunner,
        paths: &paths,
        home_ssh_config,
        hosts_path: Path::new(crate::services::hosts_file::HOSTS_FILE_PATH),
    };
    connect_profile_with_deps(&deps, profile_id, bootstrap_password, password).await
}

/// Everything Connect touches outside its arguments, so it can run against temp files.
struct ConnectDeps<'a> {
    runner: &'a dyn CommandRunner,
    paths: &'a ClusterDeckPaths,
    home_ssh_config: Result<PathBuf, String>,
    hosts_path: &'a Path,
}

/// Bootstrap shares the host's SSH stage budget, but never gets less than this: auth retries on a
/// live host must not starve the key deployment.
const BOOTSTRAP_MIN_BUDGET: Duration = Duration::from_secs(15);

async fn connect_profile_with_deps(
    deps: &ConnectDeps<'_>,
    profile_id: String,
    bootstrap_password: Option<String>,
    password: Option<String>,
) -> Result<ConnectionResult, String> {
    let runner = deps.runner;
    let paths = deps.paths;
    let op = progress::begin(&profile_id);
    op.emit(Step::Resolve, State::Running, "Resolving endpoints…");
    // Read before the refresh persists a moved endpoint, so the move can be reported.
    let stored = store::get_profile(paths, &profile_id).ok();
    let loaded = load_profile_or_mark_down(runner, paths, &profile_id).await;
    emit_resolved(&op, &loaded);
    let profile = loaded?;
    let mut healed = Vec::new();
    if let Some(before) = stored.filter(|p| p.local_runtime.is_some()) {
        for moved in recreate::endpoint_moves(&before, &profile) {
            if moved.healed {
                op.emit(Step::Resolve, State::Warn, moved.message.clone());
                healed.push(moved.message);
            } else {
                op.emit(Step::Resolve, State::Ok, moved.message);
            }
        }
    }
    let pwd = password.as_deref();

    let host_futures = profile.hosts.iter().map(|host| async {
        op.emit(
            Step::Ssh,
            State::Running,
            format!("SSH to {}…", host_label(host)),
        );
        let deadline = tokio::time::Instant::now() + ssh::stage_budget(profile.bastion.as_ref());
        let mut probe = ssh::probe_with_retry(
            runner,
            host,
            profile.bastion.as_ref(),
            profile.bootstrap.retries,
            Duration::from_secs(profile.bootstrap.retry_delay_secs),
            pwd,
        )
        .await;

        // The bootstrap-to-key flow only applies to key-auth hosts: it deploys a public key via
        // a one-time password, which makes no sense for a host permanently configured for
        // password auth (it already has a working, ongoing auth method).
        if !probe.reachable
            && profile.bootstrap.enabled
            && host.auth == AuthMode::Key
            && !ssh::is_no_answer_error(&probe.detail)
        {
            if let Some(bpwd) = bootstrap_password.as_ref() {
                op.emit(
                    Step::Ssh,
                    State::Running,
                    format!("Bootstrapping SSH key on {}…", host_label(host)),
                );
                let budget = deadline
                    .saturating_duration_since(tokio::time::Instant::now())
                    .max(BOOTSTRAP_MIN_BUDGET);
                let bootstrap = ssh::bootstrap_host(
                    runner,
                    host,
                    profile.bastion.as_ref(),
                    bpwd,
                    profile.bootstrap.retries,
                    Duration::from_secs(profile.bootstrap.retry_delay_secs),
                );
                let boot_res = tokio::time::timeout(budget, bootstrap)
                    .await
                    .unwrap_or_else(|_| BootstrapResult {
                        host: host.name.clone(),
                        key_deployed: false,
                        verified: false,
                        detail: format!(
                            "timed out after {}s; the key may already be deployed; Connect again",
                            budget.as_secs()
                        ),
                    });

                if boot_res.verified {
                    probe.reachable = true;
                    probe.detail = boot_res.detail;
                } else if !boot_res.detail.is_empty() {
                    probe.detail = format!("Bootstrap failed: {}", boot_res.detail);
                }
            }
        }

        emit_probe_result(
            &op,
            host,
            host_was_checked(&profile, host, pwd),
            probe.reachable,
            &probe.detail,
        );
        HostStageResult {
            host: host.name.clone(),
            reachable: probe.reachable,
            detail: probe.detail,
        }
    });

    let (host_stage_results, mut retrusted) =
        recreate::track_host_keys(futures::future::join_all(host_futures)).await;
    for label in &retrusted {
        let message = recreate::host_key_message(label);
        op.emit(Step::Ssh, State::Warn, message.clone());
        healed.push(message);
    }

    let mut errors = Vec::new();

    let mut aliases_written = false;
    match ssh_config::write_profile_config(paths, &profile) {
        Ok(_) => match &deps.home_ssh_config {
            Ok(home_ssh_config) => match ssh_config::ensure_ssh_include(home_ssh_config, paths) {
                Ok(_) => {
                    aliases_written = true;
                }
                Err(e) => {
                    errors.push(format!("alias include generation failed: {e}"));
                }
            },
            Err(e) => {
                errors.push(e.clone());
            }
        },
        Err(e) => {
            errors.push(format!("alias write failed: {e}"));
        }
    }

    // Only alias errors have been collected so far.
    for e in &errors {
        op.emit(Step::Ssh, State::Warn, e.clone());
    }

    let any_host_reachable = host_stage_results.iter().any(|h| h.reachable);
    let mut kubeconfig_summary = None;
    if profile.kubeconfig.is_some() {
        if any_host_reachable {
            op.emit(Step::Kubeconfig, State::Running, "Fetching kubeconfig…");
        } else {
            op.emit(
                Step::Kubeconfig,
                State::Warn,
                "Kubeconfig fetch skipped: no host is reachable",
            );
        }
    }

    if profile.kubeconfig.is_some() && any_host_reachable {
        let stored_path = paths.kubeconfig_file(&profile_id);
        let before = recreate::cluster_identity(&stored_path);
        let (fetched, fetch_retrusted) = recreate::track_host_keys(
            crate::services::kubeconfig::fetch_and_store(runner, paths, &profile, pwd),
        )
        .await;
        emit_fetched(&op, &fetched);
        for label in fetch_retrusted {
            if !retrusted.contains(&label) {
                let message = recreate::host_key_message(&label);
                op.emit(Step::Ssh, State::Warn, message.clone());
                healed.push(message);
                retrusted.push(label);
            }
        }
        let after = fetched
            .is_ok()
            .then(|| recreate::cluster_identity(&stored_path))
            .flatten();
        if let (Some(before), Some(after)) = (before, after) {
            if let Some(message) =
                recreate::kubeconfig_change(before, after, profile.bastion.is_some())
            {
                op.emit(Step::Kubeconfig, State::Warn, message);
                healed.push(message.to_string());
            }
        }
        match fetched {
            Ok(mut summary) => {
                if let Some(e) = summary.tunnel_error.take() {
                    errors.push(e);
                }
                kubeconfig_summary = Some(summary);
            }
            Err(e) => {
                errors.push(format!("kubeconfig fetch failed: {e}"));
            }
        }
    }

    let kubeconfig_path = paths.kubeconfig_file(&profile_id);
    // A previous merge may have created an unauthenticated placeholder. When this Connect
    // attempt cannot fetch credentials, never verify that stale file as if it were fresh.
    let kubeconfig_exists =
        has_kubeconfig_to_verify(&profile, kubeconfig_summary.is_some(), &kubeconfig_path);
    let target_context = resolve_verify_context(&profile, &kubeconfig_path);

    if kubeconfig_exists {
        op.emit(Step::Verify, State::Running, "Verifying cluster access…");
    }
    let (mut verification, verify_err) = if kubeconfig_exists {
        verify::verify_cluster_detailed(runner, &kubeconfig_path, &target_context).await
    } else {
        (
            VerificationResult {
                ssh: false,
                kubeconfig: false,
                kubernetes: false,
                node_count: None,
                kubernetes_version: None,
                api_endpoint: None,
                last_verified: None,
                recreated: None,
            },
            None,
        )
    };

    if kubeconfig_exists {
        emit_verified(&op, &verification, verify_err.as_deref());
    }
    if let Some(err) = verify_err {
        errors.push(format!("kubernetes verification failed: {err}"));
    }

    verification.kubeconfig = kubeconfig_exists;

    let mut endpoints = Vec::new();
    // W5a-D3: when nothing answers on any host and the cluster does not verify either, discovery
    // and name mapping would only wait for timeouts. An auth failure is an answer, and a verified
    // kubeconfig is usable without SSH, so both keep them.
    // Reason: fail fast on a dead VM. Cost: hosts/DNS records are not rewritten from this attempt
    // (the last known ones stay). Escape hatch: the next Connect that gets an answer.
    let nothing_answers = !verification.kubernetes
        && !host_stage_results.is_empty()
        && host_stage_results
            .iter()
            .all(|h| !h.reachable && ssh::is_no_answer_error(&h.detail));
    if nothing_answers {
        if profile.host_mapping != crate::services::config::HostMapping::Off {
            op.emit(Step::Dns, State::Warn, "skipped: no reachable host");
        }
    } else {
        // Discover endpoints (Ingress, APISIX, Istio, Gateway API, Services)
        let mut discovery_res: Result<crate::services::k8s_endpoints::DiscoveryResult, String> =
            Err("kubernetes verification failed or kubeconfig missing".to_string());
        if verification.kubernetes && kubeconfig_exists {
            let default_ip = profile.hosts.first().map(|h| h.address.as_str());
            match crate::services::k8s_endpoints::discover_cluster_endpoints_detailed(
                runner,
                &kubeconfig_path,
                default_ip,
                profile.gateway_address.as_deref(),
            )
            .await
            {
                Ok(discovered) => {
                    endpoints = discovered.endpoints.clone();
                    discovery_res = Ok(discovered);
                }
                Err(e) => {
                    op.emit(
                        Step::Verify,
                        State::Warn,
                        format!("endpoint discovery warning: {e}"),
                    );
                    errors.push(format!("endpoint discovery warning: {e}"));
                    discovery_res = Err(e);
                }
            }
        } else if profile.kubeconfig.is_none() {
            discovery_res = Ok(crate::services::k8s_endpoints::DiscoveryResult {
                endpoints: Vec::new(),
                succeeded_kinds: Vec::new(),
                failed_kinds: Vec::new(),
                errors_by_kind: Vec::new(),
            });
        }

        let current_profile = store::load_profiles(paths)
            .ok()
            .and_then(|ps| ps.into_iter().find(|p| p.id == profile_id))
            .unwrap_or_else(|| profile.clone());

        let maps_names = current_profile.host_mapping != crate::services::config::HostMapping::Off;
        if maps_names {
            op.emit(Step::Dns, State::Running, "Updating local name resolution…");
        }
        let errors_before_dns = errors.len();

        if let Err(e) = write_connect_hosts_block(
            runner,
            paths,
            deps.hosts_path,
            &current_profile,
            &discovery_res,
        )
        .await
        {
            errors.push(e);
        }

        cache_off_mode_connect_endpoints(paths, &current_profile, &discovery_res).await;

        match crate::commands::local_dns::SystemDns::resolve() {
            Ok(dns) => {
                let discovery = discovery_res.as_ref().map_err(|e| e.as_str());
                crate::commands::local_dns::refresh_local_dns_on_connect_detailed(
                    paths,
                    &dns.env(),
                    &profile_id,
                    discovery,
                    &mut errors,
                )
                .await;
            }
            Err(e) => {
                if current_profile.host_mapping == crate::services::config::HostMapping::LocalDns {
                    errors.push(format!("local DNS resolution failed: {e}"));
                }
            }
        }

        if maps_names {
            let dns_errors = &errors[errors_before_dns..];
            if dns_errors.is_empty() {
                op.emit(Step::Dns, State::Ok, "Name resolution updated");
            }
            for e in dns_errors {
                op.emit(Step::Dns, State::Warn, e.clone());
            }
        }
    }

    // If this profile was previously merged into ~/.kube/config, auto-sync fresh credentials
    if verification.kubernetes && kubeconfig_exists {
        if let Some(e) =
            auto_merge_if_present(runner, paths, &profile, CurrentContext::Select).await
        {
            errors.push(e);
        }
    }

    if !healed.is_empty() {
        verification.recreated = Some(RecreateNotice {
            detected_at: Utc::now().to_rfc3339(),
            healed,
        });
    }

    settle_connect_status(paths, &profile, pwd, any_host_reachable, &mut verification);

    Ok(ConnectionResult {
        hosts: host_stage_results,
        aliases_written,
        kubeconfig: kubeconfig_summary,
        verification,
        endpoints,
        errors,
    })
}

async fn cache_off_mode_connect_endpoints(
    paths: &ClusterDeckPaths,
    profile: &Profile,
    discovery: &Result<crate::services::k8s_endpoints::DiscoveryResult, String>,
) {
    if profile.host_mapping == crate::services::config::HostMapping::Off {
        if let Ok(discovered) = discovery {
            let _guard = crate::commands::local_dns::lock_lane().await;
            let _ = crate::commands::local_dns::update_endpoint_cache(
                &paths.endpoints_cache_file(),
                &profile.id,
                &discovered.endpoints,
                Some(&discovered.succeeded_kinds),
            );
        }
    }
}

/// Every discovery kind as owned strings: a total discovery failure is "all kinds failed".
fn all_discovery_kinds() -> Vec<String> {
    crate::services::k8s_endpoints::DISCOVERY_KINDS
        .iter()
        .map(|k| k.to_string())
        .collect()
}

/// Endpoints for a Hosts-mode block write: a total discovery failure keeps every previous record
/// exactly like a partial one keeps its failed kinds' records.
fn hosts_endpoints_for(
    cache_path: &Path,
    hosts_path: &Path,
    profile_id: &str,
    discovery: &Result<crate::services::k8s_endpoints::DiscoveryResult, String>,
) -> Vec<DiscoveredEndpoint> {
    match discovery {
        Ok(res) => merge_discovered_endpoints(
            cache_path,
            hosts_path,
            profile_id,
            &res.endpoints,
            &res.succeeded_kinds,
            &res.failed_kinds,
        ),
        Err(_) => merge_discovered_endpoints(
            cache_path,
            hosts_path,
            profile_id,
            &[],
            &[],
            &all_discovery_kinds(),
        ),
    }
}

/// Hosts-mode part of Connect: writes the profile's /etc/hosts block from this discovery.
/// Runs inside the local DNS lane and re-reads the profile there (D-LANE): a save to Off or
/// LocalDns that completed after Connect loaded its snapshot must not get its block back.
/// Lock order stays profile write lock -> lane -> MANAGER_MUTEX -> tunnel slots (only the lane
/// is taken here).
pub(crate) async fn write_connect_hosts_block(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    hosts_path: &Path,
    snapshot: &Profile,
    discovery_res: &Result<crate::services::k8s_endpoints::DiscoveryResult, String>,
) -> Result<(), String> {
    let _lane_lock = crate::commands::local_dns::lock_lane().await;
    let Ok(current) = store::get_profile(paths, &snapshot.id) else {
        return Ok(());
    };
    if current.host_mapping != crate::services::config::HostMapping::Hosts {
        return Ok(());
    }
    let hosts_endpoints = hosts_endpoints_for(
        &paths.endpoints_cache_file(),
        hosts_path,
        &current.id,
        discovery_res,
    );
    crate::services::hosts_file::upsert_hosts_block_with_endpoints_at(
        runner,
        hosts_path,
        &current,
        &hosts_endpoints,
    )
    .await
    .map_err(|e| format!("hosts file update failed: {e}"))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScanEndpointsResult {
    pub endpoints: Vec<DiscoveredEndpoint>,
    pub warning: Option<String>,
}

pub async fn discover_cluster_endpoints_cmd(
    profile_id: String,
) -> Result<ScanEndpointsResult, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    let cache_res = crate::commands::local_dns::SystemDns::resolve()
        .map(|dns| crate::commands::local_dns::cache_path(&dns.env()));
    discover_cluster_endpoints_internal(&runner, &paths, cache_res, &profile_id).await
}

pub async fn discover_cluster_endpoints_internal(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    cache_path_res: Result<PathBuf, String>,
    profile_id: &str,
) -> Result<ScanEndpointsResult, String> {
    let profile = load_profile_fresh(runner, paths, profile_id).await?;
    let kubeconfig_path = paths.kubeconfig_file(profile_id);

    if !kubeconfig_path.exists() {
        return Err("kubeconfig not found for profile; please connect first".to_string());
    }

    let default_ip = profile.hosts.first().map(|h| h.address.as_str());
    let discovery = crate::services::k8s_endpoints::discover_cluster_endpoints_detailed(
        runner,
        &kubeconfig_path,
        default_ip,
        profile.gateway_address.as_deref(),
    )
    .await?;

    // D4 (#102): retain discovery errors alongside cache errors; a partial scan is not
    // authoritative. One combined warning keeps the IPC stable; split it if UI needs categories.
    let mut warnings: Vec<String> = discovery
        .errors_by_kind
        .iter()
        .map(|(kind, error)| {
            format!(
                "{}: {error}",
                crate::services::k8s_endpoints::display_kind_name(kind)
            )
        })
        .collect();
    match cache_path_res {
        Ok(cache_file) => {
            // Discovery ran without any lock: a delete may have completed meanwhile, and an
            // unguarded write would resurrect the deleted profile's cache entry.
            let _lane_lock = crate::commands::local_dns::lock_lane().await;
            if store::get_profile(paths, profile_id).is_ok() {
                if let Err(e) = crate::commands::local_dns::update_endpoint_cache(
                    &cache_file,
                    profile_id,
                    &discovery.endpoints,
                    Some(&discovery.succeeded_kinds),
                ) {
                    warnings.push(format!("failed to update endpoint cache: {e}"));
                }
            }
        }
        Err(e) => {
            warnings.push(format!("failed to initialize DNS environment: {e}"));
        }
    }

    Ok(ScanEndpointsResult {
        endpoints: discovery.endpoints,
        warning: (!warnings.is_empty()).then(|| warnings.join("; ")),
    })
}

/// Endpoints to write for a Hosts profile. Succeeded kinds contribute exactly their fresh
/// results (a host a succeeded kind no longer reports is gone); only FAILED kinds keep their
/// previous records. Attribution comes from the endpoints cache as it was BEFORE this update;
/// an old /etc/hosts line is re-added only when the cache ties it to a failed kind. When the
/// cache cannot attribute a host, preserve it during partial failure and persist that unknown
/// attribution until a fully successful discovery can replace it.
pub fn merge_discovered_endpoints(
    cache_path: &Path,
    hosts_path: &Path,
    profile_id: &str,
    discovered: &[DiscoveredEndpoint],
    succeeded_kinds: &[String],
    failed_kinds: &[String],
) -> Vec<DiscoveredEndpoint> {
    if failed_kinds.is_empty() {
        let _ = crate::commands::local_dns::update_endpoint_cache(
            cache_path, profile_id, discovered, None,
        );
        return discovered.to_vec();
    }

    let previous = crate::commands::local_dns::cached_endpoints(cache_path, profile_id);
    let is_known_kind = |src: &str| crate::services::k8s_endpoints::DISCOVERY_KINDS.contains(&src);
    let kind_of: std::collections::HashMap<&str, &str> = previous
        .iter()
        .filter(|ep| is_known_kind(&ep.source))
        .map(|ep| (ep.host.as_str(), ep.source.as_str()))
        .collect();

    let mut merged = crate::commands::local_dns::merge_endpoints(
        previous.clone(),
        discovered,
        Some(succeeded_kinds),
    );

    if let Ok(hosts_content) = std::fs::read_to_string(hosts_path) {
        if let Some(lines) =
            crate::services::hosts_file::get_profile_hosts_block(&hosts_content, profile_id)
        {
            for line in lines {
                let parts: Vec<&str> = line.split_whitespace().collect();
                if parts.len() < 2 {
                    continue;
                }
                let (ip, host) = (parts[0], parts[1]);
                let keep = match kind_of.get(host) {
                    Some(kind) => failed_kinds.iter().any(|k| k == kind),
                    None => true,
                };
                if keep
                    && !crate::services::validate::is_node_alias_host(host, profile_id)
                    && crate::services::validate::is_safe_host_domain(host)
                    && crate::services::validate::is_safe_ip_address(ip)
                    && !merged.iter().any(|ep| ep.host == host)
                {
                    merged.push(crate::services::k8s_endpoints::DiscoveredEndpoint {
                        id: crate::services::k8s_endpoints::DiscoveredEndpoint::compute_id(
                            "cached", "", host,
                        ),
                        host: host.to_string(),
                        ip: ip.to_string(),
                        source: "cached".to_string(),
                        resource_name: String::new(),
                        backend_service: None,
                        backend_upstream: None,
                        sso_oidc: false,
                    });
                }
            }
        }
    }

    // D2 (#102): persist recovered legacy hosts too. Unknown attribution may retain stale
    // records during failures; a fully successful scan replaces the cache above.
    let _ =
        crate::commands::local_dns::update_endpoint_cache(cache_path, profile_id, &merged, None);
    merged
}

pub async fn sync_hosts_file_cmd(profile_id: String) -> Result<SyncHostsResult, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    sync_hosts_file_with_deps(
        &runner,
        &paths,
        Path::new(crate::services::hosts_file::HOSTS_FILE_PATH),
        &profile_id,
    )
    .await
}

pub async fn sync_hosts_file_with_deps(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    hosts_path: &Path,
    profile_id: &str,
) -> Result<SyncHostsResult, String> {
    let profile = load_profile_running(runner, paths, profile_id).await?;
    let kubeconfig_path = paths.kubeconfig_file(profile_id);

    let discovery_res: Result<crate::services::k8s_endpoints::DiscoveryResult, String> =
        if kubeconfig_path.exists() {
            let default_ip = profile.hosts.first().map(|h| h.address.as_str());
            crate::services::k8s_endpoints::discover_cluster_endpoints_detailed(
                runner,
                &kubeconfig_path,
                default_ip,
                profile.gateway_address.as_deref(),
            )
            .await
        } else if profile.kubeconfig.is_none() {
            Ok(crate::services::k8s_endpoints::DiscoveryResult {
                endpoints: Vec::new(),
                succeeded_kinds: Vec::new(),
                failed_kinds: Vec::new(),
                errors_by_kind: Vec::new(),
            })
        } else {
            Err("kubeconfig not found for profile; please connect first".to_string())
        };

    if profile.host_mapping == crate::services::config::HostMapping::LocalDns {
        let dns = crate::commands::local_dns::SystemDns::resolve()?;
        return crate::commands::local_dns::sync_local_dns_profile_detailed(
            paths,
            &dns.env(),
            hosts_path,
            &profile,
            match &discovery_res {
                Ok(res) => Ok(res.clone()),
                Err(e) => Err(e.as_str()),
            },
        )
        .await;
    }

    // D1 (#102): discovery stays outside the lane to avoid blocking saves on network I/O.
    // Re-read under the lane before any mutation; a mode change requires a new Sync action.
    let _lane = crate::commands::local_dns::lock_lane().await;
    let profile = store::get_profile(paths, profile_id)?;
    if profile.host_mapping != crate::services::config::HostMapping::Hosts {
        return Err("Host mapping changed or is off; refresh the profile before syncing".into());
    }

    let endpoints = hosts_endpoints_for(
        &paths.endpoints_cache_file(),
        hosts_path,
        profile_id,
        &discovery_res,
    );
    let warning = match &discovery_res {
        Ok(res) if !res.failed_kinds.is_empty() => {
            let names: Vec<&str> = res
                .failed_kinds
                .iter()
                .map(|k| crate::services::k8s_endpoints::display_kind_name(k))
                .collect();
            Some(format!(
                "Endpoint discovery partially failed for: {}; keeping last known records.",
                names.join(", ")
            ))
        }
        Ok(_) => None,
        Err(_) => Some(
            "Could not discover endpoints (Connect first); keeping last known records.".to_string(),
        ),
    };
    crate::services::hosts_file::upsert_hosts_block_with_endpoints_at(
        runner, hosts_path, &profile, &endpoints,
    )
    .await?;

    let hosts_count = profile.hosts.len() + if profile.bastion.is_some() { 1 } else { 0 };
    let endpoints_count = endpoints.len();

    // Warning only: the block is already written, so our entries are in the file now.
    let written = std::fs::read_to_string(hosts_path).unwrap_or_default();
    let conflicts = crate::services::hosts_file::find_hostname_conflicts(&written, profile_id);

    Ok(SyncHostsResult {
        success: warning.is_none(),
        endpoints_count,
        hosts_count,
        endpoints,
        message: if let Some(w) = &warning {
            w.clone()
        } else {
            format!(
                "Successfully synced {hosts_count} host(s) and {endpoints_count} cluster endpoint(s) to /etc/hosts"
            )
        },
        warning,
        conflicts,
        dns_conflicts: vec![],
        skipped_hosts: vec![],
        dns_prompted: false,
    })
}

pub async fn get_hosts_file_status(profile_id: String) -> Result<HostsFileStatus, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let profile = store::get_profile(&paths, &profile_id)?;
    let existing =
        std::fs::read_to_string(crate::services::hosts_file::HOSTS_FILE_PATH).unwrap_or_default();

    let active_opt = crate::services::hosts_file::get_profile_hosts_block(&existing, &profile_id);
    let is_synced = active_opt.is_some();
    let active_entries = active_opt.unwrap_or_default();

    let pending_block =
        crate::services::hosts_file::render_hosts_block_with_endpoints(&profile, &[])?;
    let pending_entries: Vec<String> = pending_block
        .lines()
        .filter(|l| !l.starts_with('#') && !l.trim().is_empty())
        .map(|s| s.to_string())
        .collect();

    // D1: current reality (what /etc/hosts resolves now), not a prediction of a future sync.
    let conflicts = crate::services::hosts_file::find_hostname_conflicts(&existing, &profile_id);

    Ok(HostsFileStatus {
        managed_by_profile: profile.host_mapping == crate::services::config::HostMapping::Hosts,
        is_synced,
        active_entries,
        pending_entries,
        conflicts,
    })
}

pub async fn remove_hosts_file_cmd(profile_id: String) -> Result<SyncHostsResult, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let profile = store::get_profile(&paths, &profile_id)?;
    if profile.host_mapping == crate::services::config::HostMapping::LocalDns {
        let dns = crate::commands::local_dns::SystemDns::resolve()?;
        return crate::commands::local_dns::remove_local_dns_profile(
            &paths,
            &dns.env(),
            crate::commands::local_dns::hosts_path(),
            &profile_id,
        )
        .await;
    }
    let runner = SystemRunner;
    crate::services::hosts_file::remove_hosts_block(&runner, &profile_id).await?;

    Ok(SyncHostsResult {
        success: true,
        endpoints_count: 0,
        hosts_count: 0,
        endpoints: vec![],
        message: format!("Successfully removed entries for profile '{profile_id}' from /etc/hosts"),
        warning: None,
        conflicts: vec![],
        dns_conflicts: vec![],
        skipped_hosts: vec![],
        dns_prompted: false,
    })
}

pub async fn open_ssh_session(
    profile_id: String,
    host_name: String,
) -> Result<Option<String>, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let runner = SystemRunner;
    let profile = load_profile_running(&runner, &paths, &profile_id).await?;

    let target_host = profile
        .hosts
        .iter()
        .find(|h| h.name == host_name)
        .ok_or_else(|| format!("host not found: {host_name}"))?;

    ssh_config::write_profile_config(&paths, &profile)?;
    let home = std::env::var("HOME").map_err(|e| e.to_string())?;
    let home_ssh_config = PathBuf::from(home).join(".ssh").join("config");
    ssh_config::ensure_ssh_include(&home_ssh_config, &paths)?;
    // Side-effect-only probe, result intentionally discarded: accept-new records this (possibly
    // just-recreated) VM's host key, and a changed key gets its stale known_hosts entry pruned,
    // so the interactive Terminal session below doesn't open onto a host-key failure. Terminal
    // reports its own connection errors, so there is nothing useful to do with the outcome here.
    let _ = ssh::probe_key_auth(&runner, target_host, profile.bastion.as_ref()).await;

    let alias = ssh_config::ssh_alias(&profile.id, &host_name);
    // Settings are read here (not passed from the frontend) so the UI cannot inject a terminal id.
    let saved = app_settings::load_settings(&paths).terminal;
    launch_ssh_session(&runner, saved.as_deref(), alias).await
}

/// Opens `ssh <alias>` in the chosen terminal. Returns a status note when the saved terminal
/// is gone and the default was used. The alias resolves through the
/// `Include ~/.clusterdeck/ssh/*.conf` block ensured by the caller.
async fn launch_ssh_session(
    runner: &dyn CommandRunner,
    saved_terminal: Option<&str>,
    alias: String,
) -> Result<Option<String>, String> {
    // The alias becomes a shell/AppleScript token (Terminal, iTerm2), and host names are only
    // loosely validated at persistence, so re-check a strict charset at this sink.
    if !alias
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        || alias.starts_with('-')
    {
        return Err(format!("unsafe ssh alias: {alias}"));
    }
    let (terminal, note) = app_settings::resolve_choice(
        runner,
        AppKind::Terminal,
        saved_terminal,
        "the default SSH handler",
    )
    .await?;
    match terminal {
        Some(id) => {
            crate::services::process::open_terminal(
                runner,
                Some(&id),
                &TerminalCommand::Argv(vec!["ssh".to_string(), alias]),
            )
            .await?
        }
        None => {
            crate::services::process::open_with_system(
                runner,
                &[format!("ssh://{alias}")],
                "failed to open ssh session",
            )
            .await?
        }
    }
    Ok(note)
}

pub async fn backup_kubeconfig(
    move_file: Option<bool>,
) -> Result<crate::services::kubeconfig::BackupKubeconfigResult, String> {
    crate::services::kubeconfig::backup_user_kubeconfig(move_file.unwrap_or(true))
}

pub async fn merge_kubeconfig_to_system(
    profile_id: String,
    backup_first: Option<bool>,
) -> Result<crate::services::kubeconfig::MergeKubeconfigResult, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let profile = store::get_profile(&paths, &profile_id)?;
    let runner = SystemRunner;
    let res = crate::services::kubeconfig::merge_profile_kubeconfig_to_user_config(
        &runner,
        &paths,
        &profile,
        backup_first.unwrap_or(true),
        CurrentContext::Select,
    )
    .await?;

    if let Ok(Some(mut s)) = state::get_status(&paths, &profile_id) {
        s.kubeconfig = true;
        let _ = state::save_status(&paths, &profile_id, s);
    }

    Ok(res)
}

pub async fn list_kubeconfig_backups(
) -> Result<Vec<crate::services::kubeconfig::KubeconfigBackupInfo>, String> {
    crate::services::kubeconfig::list_kubeconfig_backups()
}

pub async fn restore_kubeconfig_backup(
    filename: String,
) -> Result<crate::services::kubeconfig::BackupKubeconfigResult, String> {
    crate::services::kubeconfig::restore_kubeconfig_backup(&filename)
}

pub async fn delete_kubeconfig_backup(filename: String) -> Result<(), String> {
    crate::services::kubeconfig::delete_kubeconfig_backup(&filename)
}

pub async fn get_user_kubeconfig_details(
    include_raw: Option<bool>,
) -> Result<crate::services::kubeconfig::UserKubeconfigDetails, String> {
    crate::services::kubeconfig::get_user_kubeconfig_details(include_raw.unwrap_or(false))
}

pub async fn set_current_context(context_name: String) -> Result<(), String> {
    crate::services::kubeconfig::set_current_context(&context_name)
}

pub async fn delete_user_kube_context(context_name: String) -> Result<(), String> {
    crate::services::kubeconfig::delete_user_kube_context(&context_name)
}

pub async fn list_managed_profile_kubeconfigs(
) -> Result<Vec<crate::services::kubeconfig::ManagedProfileKubeconfig>, String> {
    let paths = ClusterDeckPaths::resolve()?;
    crate::services::kubeconfig::list_managed_profile_kubeconfigs(&paths)
}

pub async fn open_path_in_finder(path: String) -> Result<(), String> {
    let runner = SystemRunner;
    crate::services::kubeconfig::open_path_in_finder(&runner, &path).await
}

/// Returns a status note when the saved browser is gone and the system default was used.
pub async fn open_url_in_browser(url: String) -> Result<Option<String>, String> {
    if !crate::services::validate::is_safe_open_url(&url) {
        return Err(
            "invalid URL: must start with http:// or https:// and must not contain spaces or control characters"
                .to_string(),
        );
    }
    let saved = app_settings::load_settings(&ClusterDeckPaths::resolve()?).browser;
    open_url(&SystemRunner, saved.as_deref(), url.trim().to_string()).await
}

/// `open <url>` for the system default browser, `open -b <bundle id> <url>` for a chosen one.
/// The bundle id is re-checked against the catalog here, not only at save time, because it
/// comes from a user-editable file and goes straight into argv.
async fn open_url(
    runner: &dyn CommandRunner,
    saved_browser: Option<&str>,
    url: String,
) -> Result<Option<String>, String> {
    let (browser, note) = app_settings::resolve_choice(
        runner,
        AppKind::Browser,
        saved_browser,
        "the system default browser",
    )
    .await?;
    let args = match browser {
        Some(id) => vec!["-b".to_string(), id, url],
        None => vec![url],
    };
    crate::services::process::open_with_system(runner, &args, "failed to open browser").await?;
    Ok(note)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::config::{BootstrapPolicy, Host};
    use crate::services::process::CommandOutput;
    use async_trait::async_trait;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Mutex;

    struct AlwaysSucceedsRunner {
        calls: AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for AlwaysSucceedsRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    /// Records every call; `mdfind` finds nothing, everything else succeeds.
    #[derive(Default)]
    struct RecordingRunner {
        calls: std::sync::Mutex<Vec<(String, Vec<String>)>>,
    }

    #[async_trait]
    impl CommandRunner for RecordingRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.calls
                .lock()
                .unwrap()
                .push((bin.to_string(), args.to_vec()));
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    fn recorded(r: &RecordingRunner, bin: &str) -> Vec<Vec<String>> {
        r.calls
            .lock()
            .unwrap()
            .iter()
            .filter(|(b, _)| b == bin)
            .map(|(_, a)| a.clone())
            .collect()
    }

    #[tokio::test]
    async fn open_url_unset_uses_plain_open() {
        let r = RecordingRunner::default();
        let note = open_url(&r, None, "https://a.example".into())
            .await
            .unwrap();
        assert_eq!(note, None);
        assert_eq!(recorded(&r, "open"), vec![vec!["https://a.example"]]);
    }

    #[tokio::test]
    async fn open_url_chosen_browser_uses_bundle_id() {
        let r = RecordingRunner::default();
        // Safari is bundled, so no installed-app lookup is needed.
        open_url(&r, Some("com.apple.Safari"), "https://a.example".into())
            .await
            .unwrap();
        assert_eq!(
            recorded(&r, "open"),
            vec![vec!["-b", "com.apple.Safari", "https://a.example"]]
        );
    }

    #[tokio::test]
    async fn open_url_falls_back_to_default_with_note_when_app_missing() {
        let r = RecordingRunner::default();
        // `exists` is injected so the real filesystem (an installed Zen) cannot affect the result.
        let (app, note) = app_settings::resolve_choice_with(
            &r,
            AppKind::Browser,
            Some("app.zen-browser.zen"),
            "the system default browser",
            &|_| false,
        )
        .await
        .unwrap();
        assert_eq!(app, None);
        assert!(note.unwrap().contains("not installed"));
    }

    #[tokio::test]
    async fn open_url_tampered_settings_id_falls_back_with_note_and_plain_open() {
        let r = RecordingRunner::default();
        let note = open_url(&r, Some("-a/evil"), "https://a.example".into())
            .await
            .unwrap();
        assert!(note
            .unwrap()
            .contains("ignored; using the system default browser"));
        assert_eq!(recorded(&r, "open"), vec![vec!["https://a.example"]]);
    }

    #[tokio::test]
    async fn tampered_settings_json_falls_back_for_ssh_and_url() {
        let dir = std::env::temp_dir().join(format!("clusterdeck-tamper-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        let paths = ClusterDeckPaths::at(dir.clone());
        std::fs::create_dir_all(&paths.base).unwrap();
        std::fs::write(
            paths.settings_file(),
            r#"{"browser":"com.evil.App","terminal":"-a/evil"}"#,
        )
        .unwrap();
        let s = app_settings::load_settings(&paths);
        let r = RecordingRunner::default();
        let note = launch_ssh_session(&r, s.terminal.as_deref(), "cd-p-h".into())
            .await
            .unwrap();
        assert!(note.unwrap().contains("default SSH handler"));
        assert_eq!(recorded(&r, "open"), vec![vec!["ssh://cd-p-h"]]);
        assert!(
            open_url(&r, s.browser.as_deref(), "https://a.example".into())
                .await
                .unwrap()
                .is_some()
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn launch_ssh_session_default_uses_ssh_scheme() {
        let r = RecordingRunner::default();
        launch_ssh_session(&r, None, "cd-p-h".into()).await.unwrap();
        assert_eq!(recorded(&r, "open"), vec![vec!["ssh://cd-p-h"]]);
        assert!(recorded(&r, "osascript").is_empty());
    }

    #[tokio::test]
    async fn launch_ssh_session_terminals_get_expected_launch_shape() {
        let r = RecordingRunner::default();
        launch_ssh_session(&r, Some("com.apple.Terminal"), "cd-p-h".into())
            .await
            .unwrap();
        let scripts = recorded(&r, "osascript");
        assert!(scripts[0][1].contains("do script \"'ssh' 'cd-p-h'\""));
    }

    #[tokio::test]
    async fn launch_ssh_session_rejects_unsafe_alias_and_unknown_terminal() {
        let r = RecordingRunner::default();
        for alias in ["-oProxyCommand=x", "a\"b", "a b", "a;b"] {
            assert!(launch_ssh_session(&r, None, alias.into()).await.is_err());
        }
        // An unknown saved terminal never reaches a launch recipe: default handler + note.
        let note = launch_ssh_session(&r, Some("com.evil.App"), "ok".into())
            .await
            .unwrap();
        assert!(note.is_some());
        assert_eq!(recorded(&r, "open"), vec![vec!["ssh://ok"]]);
        assert!(recorded(&r, "osascript").is_empty());
    }

    struct NeverCalledRunner;

    #[async_trait]
    impl CommandRunner for NeverCalledRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            panic!("runner should not be invoked, but was called with bin={bin}");
        }
    }

    fn key_host(name: &str) -> Host {
        Host {
            name: name.to_string(),
            address: "192.0.2.10".to_string(),
            port: 22,
            user: "root".to_string(),
            identity_file: None,
            auth: AuthMode::Key,
        }
    }

    fn password_host(name: &str) -> Host {
        Host {
            auth: AuthMode::Password,
            ..key_host(name)
        }
    }

    fn profile_with_hosts(hosts: Vec<Host>) -> Profile {
        Profile {
            id: "test".to_string(),
            name: "Test".to_string(),
            hosts,
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: None,
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        }
    }

    #[tokio::test]
    async fn off_mode_connect_replaces_successful_kinds_and_preserves_failed_kinds() {
        use crate::commands::local_dns::{cached_endpoints, update_endpoint_cache};
        use crate::services::k8s_endpoints::DiscoveryResult;

        let paths = tunnel_test_paths("off-cache");
        let profile = profile_with_hosts(vec![]);
        let endpoint = |source: &str, host: &str| DiscoveredEndpoint {
            id: host.into(),
            host: host.into(),
            ip: "192.0.2.10".into(),
            source: source.into(),
            resource_name: "ns/service".into(),
            backend_service: None,
            backend_upstream: None,
            sso_oidc: false,
        };
        let old = endpoint("ingress", "old.example.test");
        let retained = endpoint("service", "retained.example.test");
        let fresh = endpoint("ingress", "fresh.example.test");
        let cache = paths.endpoints_cache_file();
        for partial in [false, true] {
            update_endpoint_cache(&cache, &profile.id, &[old.clone(), retained.clone()], None)
                .unwrap();
            let discovery = DiscoveryResult {
                endpoints: vec![fresh.clone()],
                succeeded_kinds: if partial {
                    vec!["ingress".into()]
                } else {
                    all_discovery_kinds()
                },
                failed_kinds: if partial {
                    vec!["service".into()]
                } else {
                    vec![]
                },
                errors_by_kind: vec![],
            };
            cache_off_mode_connect_endpoints(&paths, &profile, &Ok(discovery)).await;
            let cached = cached_endpoints(&cache, &profile.id);
            assert!(cached.contains(&fresh));
            assert!(!cached.contains(&old));
            assert_eq!(cached.contains(&retained), partial);
        }
        std::fs::remove_dir_all(&paths.base).unwrap();
    }

    #[test]
    fn failed_fetch_does_not_verify_an_existing_placeholder() {
        let mut profile = profile_with_hosts(vec![password_host("m1")]);
        profile.kubeconfig = Some(crate::services::config::KubeconfigSource {
            control_plane: "m1".to_string(),
            remote_path: "/etc/kubernetes/admin.conf".to_string(),
            local_path: String::new(),
            context: "test".to_string(),
        });
        // The path is deliberately an existing file. The failed fetch must still leave the
        // verification status false; its content may be a generated placeholder or stale keys.
        assert!(!has_kubeconfig_to_verify(
            &profile,
            false,
            Path::new(file!())
        ));
        assert!(has_kubeconfig_to_verify(&profile, true, Path::new(file!())));
    }

    #[tokio::test]
    async fn bootstrap_profile_hosts_skips_password_auth_hosts() {
        let runner = AlwaysSucceedsRunner {
            calls: AtomicUsize::new(0),
        };
        let profile = profile_with_hosts(vec![key_host("m1"), password_host("m2")]);

        let results = bootstrap_profile_hosts(&runner, &profile, "irrelevant").await;

        assert_eq!(results.len(), 2);
        let key_result = results.iter().find(|r| r.host == "m1").unwrap();
        assert!(key_result.key_deployed);

        let pwd_result = results.iter().find(|r| r.host == "m2").unwrap();
        assert!(!pwd_result.key_deployed);
        assert!(!pwd_result.verified);
        assert_eq!(
            pwd_result.detail,
            "skipped: host uses password authentication"
        );

        // deploy_public_key (ssh-copy-id) + one successful probe for the key host only; the
        // password host must never reach the runner at all.
        assert_eq!(runner.calls.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn bootstrap_profile_hosts_skips_every_host_when_all_are_password_auth() {
        let runner = NeverCalledRunner;
        let profile = profile_with_hosts(vec![password_host("m1"), password_host("m2")]);

        let results = bootstrap_profile_hosts(&runner, &profile, "irrelevant").await;

        assert_eq!(results.len(), 2);
        assert!(results.iter().all(|r| !r.key_deployed && !r.verified));
    }

    #[tokio::test]
    async fn compute_ssh_reachability_keeps_cached_value_when_profile_has_no_key_hosts() {
        let runner = NeverCalledRunner;
        let profile = profile_with_hosts(vec![password_host("m1")]);

        assert!(
            compute_ssh_reachability(&runner, &profile, true, &progress::begin("reach-test")).await
        );
        assert!(
            !compute_ssh_reachability(&runner, &profile, false, &progress::begin("reach-test"))
                .await
        );
    }

    #[tokio::test]
    async fn compute_ssh_reachability_probes_key_hosts_and_ignores_password_hosts() {
        let runner = AlwaysSucceedsRunner {
            calls: AtomicUsize::new(0),
        };
        let profile = profile_with_hosts(vec![password_host("m1"), key_host("m2")]);

        // Starts from a false cached value to prove the `true` result comes from actually
        // probing the key host, not from the cached fallback.
        let reachable =
            compute_ssh_reachability(&runner, &profile, false, &progress::begin("reach-test"))
                .await;
        assert!(reachable);
        assert_eq!(runner.calls.load(Ordering::SeqCst), 1);
    }

    fn runtime() -> crate::services::config::LocalRuntimeSource {
        crate::services::config::LocalRuntimeSource {
            provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
            instance: "default".to_string(),
        }
    }

    #[test]
    fn merge_refreshed_endpoints_touches_only_endpoint_fields() {
        let mut snapshot = profile_with_hosts(vec![key_host("m1")]);
        snapshot.local_runtime = Some(runtime());
        let mut fresh = profile_with_hosts(vec![Host {
            user: "edited".to_string(),
            ..key_host("m1")
        }]);
        fresh.local_runtime = Some(runtime());
        fresh.name = "Edited name".to_string();
        fresh
            .trusted_cas
            .push(crate::services::ca_trust::TrustedCa {
                secret_ref: "ns/ca".to_string(),
                fingerprint_sha256: "a".to_string(),
                fingerprint_sha1: "b".to_string(),
                subject_cn: "cn".to_string(),
                not_after: "x".to_string(),
                trusted_at: "y".to_string(),
            });
        let mut refreshed = snapshot.clone();
        refreshed.hosts[0].address = "127.0.0.1".to_string();
        refreshed.hosts[0].port = 60022;
        refreshed.name = "Stale name".to_string();

        assert!(merge_refreshed_endpoints(&mut fresh, &snapshot, &refreshed));

        assert_eq!(fresh.hosts[0].address, "127.0.0.1");
        assert_eq!(fresh.hosts[0].port, 60022);
        assert_eq!(fresh.hosts[0].user, "edited");
        assert_eq!(fresh.name, "Edited name");
        assert_eq!(fresh.trusted_cas.len(), 1);
    }

    #[test]
    fn merge_refreshed_endpoints_keeps_concurrent_edit_of_unrefreshed_host() {
        let mut snapshot = profile_with_hosts(vec![key_host("a"), key_host("b")]);
        snapshot.local_runtime = Some(runtime());
        // Host b was edited concurrently (new address/port) while host a refreshed.
        let mut fresh = snapshot.clone();
        fresh.hosts[1].address = "198.51.100.7".to_string();
        fresh.hosts[1].port = 2200;
        let mut refreshed = snapshot.clone();
        refreshed.hosts[0].port = 60022;

        assert!(merge_refreshed_endpoints(&mut fresh, &snapshot, &refreshed));

        assert_eq!(fresh.hosts[0].port, 60022);
        assert_eq!(fresh.hosts[1].address, "198.51.100.7");
        assert_eq!(fresh.hosts[1].port, 2200);
    }

    #[test]
    fn merge_refreshed_endpoints_skips_when_local_runtime_removed_or_changed() {
        let mut snapshot = profile_with_hosts(vec![key_host("m1")]);
        snapshot.local_runtime = Some(runtime());
        let mut refreshed = snapshot.clone();
        refreshed.hosts[0].port = 60022;

        let mut removed = snapshot.clone();
        removed.local_runtime = None;
        assert!(!merge_refreshed_endpoints(
            &mut removed,
            &snapshot,
            &refreshed
        ));
        assert_eq!(removed.hosts[0].port, 22);

        let mut changed = snapshot.clone();
        changed.local_runtime.as_mut().unwrap().instance = "other".to_string();
        assert!(!merge_refreshed_endpoints(
            &mut changed,
            &snapshot,
            &refreshed
        ));
        assert_eq!(changed.hosts[0].port, 22);
    }

    /// Fake Colima whose `colima list` runs `mutate` first, simulating a concurrent writer that
    /// changes the store while the lock-free detection is in flight.
    struct MidFlightRunner<F: Fn() + Send + Sync> {
        mutate: F,
    }

    #[async_trait]
    impl<F: Fn() + Send + Sync> CommandRunner for MidFlightRunner<F> {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            let stdout = if bin == "colima" && args.first().map(String::as_str) == Some("list") {
                (self.mutate)();
                r#"{"name":"default","status":"Running","runtime":"docker"}"#
            } else if bin == "colima" {
                "Host colima\n  IdentityFile \"/k\"\n  User u\n  Hostname 127.0.0.1\n  Port 58096\n"
            } else {
                ""
            };
            Ok(CommandOutput {
                stdout: stdout.into(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    fn temp_paths(tag: &str) -> ClusterDeckPaths {
        let dir = std::env::temp_dir().join(format!("cd-lpf-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        ClusterDeckPaths::at(dir)
    }

    fn runtime_profile() -> Profile {
        let mut p = profile_with_hosts(vec![key_host("colima-vm")]);
        p.id = "colima-default".to_string();
        p.local_runtime = Some(runtime());
        p
    }

    #[tokio::test]
    async fn load_profile_fresh_does_not_resurrect_profile_deleted_mid_flight() {
        let paths = temp_paths("del");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        let p2 = paths.clone();
        let runner = MidFlightRunner {
            mutate: move || store::delete_profile(&p2, "colima-default").unwrap(),
        };

        let res = load_profile_fresh(&runner, &paths, "colima-default").await;

        assert!(res.is_err());
        assert!(store::load_profiles(&paths).unwrap().is_empty());
    }

    #[tokio::test]
    async fn load_profile_fresh_writes_nothing_when_local_runtime_removed_mid_flight() {
        let paths = temp_paths("lr");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        let p2 = paths.clone();
        let runner = MidFlightRunner {
            mutate: move || {
                let mut p = runtime_profile();
                p.local_runtime = None;
                store::upsert_profile(&p2, p).unwrap();
            },
        };

        let res = load_profile_fresh(&runner, &paths, "colima-default")
            .await
            .unwrap();

        assert!(res.local_runtime.is_none());
        let stored = store::get_profile(&paths, "colima-default").unwrap();
        assert!(stored.local_runtime.is_none());
        assert_eq!(stored.hosts[0].port, 22);
    }

    #[tokio::test]
    async fn load_profile_fresh_persists_new_port_and_rewrites_ssh_conf() {
        let paths = temp_paths("port");
        let mut p = runtime_profile();
        p.sso_username_template = Some("t-{key}".to_string());
        store::upsert_profile(&paths, p).unwrap();
        let runner = MidFlightRunner { mutate: || {} };

        let res = load_profile_fresh(&runner, &paths, "colima-default")
            .await
            .unwrap();

        assert_eq!(res.hosts[0].port, 58096);
        let stored = store::get_profile(&paths, "colima-default").unwrap();
        assert_eq!(stored.hosts[0].port, 58096);
        assert_eq!(stored.sso_username_template.as_deref(), Some("t-{key}"));
        let conf = std::fs::read_to_string(paths.ssh_conf("colima-default")).unwrap();
        assert!(conf.contains("Port 58096"), "{conf}");
    }

    #[tokio::test]
    async fn load_profile_fresh_unchanged_port_writes_no_conf() {
        let paths = temp_paths("same");
        let mut p = runtime_profile();
        p.hosts[0].port = 58096;
        p.hosts[0].address = "127.0.0.1".to_string();
        p.hosts[0].identity_file = Some("/k".to_string());
        store::upsert_profile(&paths, p).unwrap();
        let runner = MidFlightRunner { mutate: || {} };

        load_profile_fresh(&runner, &paths, "colima-default")
            .await
            .unwrap();

        assert!(!paths.ssh_conf("colima-default").exists());
    }

    #[tokio::test]
    async fn load_profile_fresh_leaves_non_local_runtime_profile_untouched() {
        let paths = temp_paths("plain");
        let mut p = runtime_profile();
        p.local_runtime = None;
        store::upsert_profile(&paths, p).unwrap();
        let runner = MidFlightRunner { mutate: || {} };

        let res = load_profile_fresh(&runner, &paths, "colima-default")
            .await
            .unwrap();

        assert_eq!(res.hosts[0].port, 22);
        assert!(!paths.ssh_conf("colima-default").exists());
    }

    /// Stored shape from a real Add-cluster profile (#165): host `colima-beluga`, instance
    /// `beluga` (a non-default Colima profile, so `ssh-config --profile beluga`).
    #[tokio::test]
    async fn load_profile_fresh_refreshes_named_colima_instance_host() {
        struct Beluga;
        #[async_trait]
        impl CommandRunner for Beluga {
            async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
                let stdout = match (bin, args.first().map(String::as_str)) {
                    ("colima", Some("list")) => {
                        r#"{"name":"beluga","status":"Running","runtime":"containerd"}"#
                    }
                    ("colima", Some("ssh-config")) => {
                        "Host colima-beluga\n  IdentityFile \"/k\"\n  User m\n  Hostname 127.0.0.1\n  Port 51930\n"
                    }
                    _ => "",
                };
                Ok(CommandOutput {
                    stdout: stdout.into(),
                    stderr: String::new(),
                    success: true,
                })
            }
        }
        let paths = temp_paths("beluga");
        let mut p = profile_with_hosts(vec![key_host("colima-beluga")]);
        p.id = "colima-beluga".to_string();
        p.hosts[0].address = "127.0.0.1".to_string();
        p.hosts[0].port = 61305;
        p.hosts[0].user = "m".to_string();
        p.local_runtime = Some(crate::services::config::LocalRuntimeSource {
            provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
            instance: "beluga".to_string(),
        });
        store::upsert_profile(&paths, p).unwrap();

        load_profile_fresh(&Beluga, &paths, "colima-beluga")
            .await
            .unwrap();

        let stored = store::get_profile(&paths, "colima-beluga").unwrap();
        assert_eq!(stored.hosts[0].port, 51930);
        let conf = std::fs::read_to_string(paths.ssh_conf("colima-beluga")).unwrap();
        assert!(conf.contains("Port 51930"), "{conf}");
    }

    struct StateRunner {
        status: &'static str,
        calls: Mutex<Vec<String>>,
    }

    #[async_trait]
    impl CommandRunner for StateRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.calls.lock().unwrap().push(bin.to_string());
            let stdout = match (bin, args.first().map(String::as_str)) {
                ("colima", Some("list")) => format!(
                    r#"{{"name":"default","status":"{}","runtime":"docker"}}"#,
                    self.status
                ),
                ("colima", Some("ssh-config")) => {
                    "Host colima\n  IdentityFile \"/k\"\n  User u\n  Hostname 127.0.0.1\n  Port 58096\n"
                        .to_string()
                }
                _ => String::new(),
            };
            Ok(CommandOutput {
                stdout,
                stderr: String::new(),
                success: true,
            })
        }
    }

    #[tokio::test]
    async fn load_profile_running_fails_fast_with_start_hint_when_vm_stopped() {
        let paths = temp_paths("stopped");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        let runner = StateRunner {
            status: "Stopped",
            calls: Mutex::new(Vec::new()),
        };

        let err = load_profile_running(&runner, &paths, "colima-default")
            .await
            .unwrap_err();

        assert!(err.contains("Colima VM 'default' is Stopped"), "{err}");
        assert!(err.contains("colima start -p default"), "{err}");
        // Nothing but discovery ran: no ssh, no terminal/open launch.
        let calls = runner.calls.lock().unwrap();
        assert!(calls.iter().all(|b| b == "colima"), "{calls:?}");
        // Stale endpoint is left alone and no conf is written.
        assert_eq!(
            store::get_profile(&paths, "colima-default").unwrap().hosts[0].port,
            22
        );
        assert!(!paths.ssh_conf("colima-default").exists());
    }

    #[tokio::test]
    async fn load_profile_running_passes_through_when_vm_running() {
        let paths = temp_paths("running");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        let runner = StateRunner {
            status: "Running",
            calls: Mutex::new(Vec::new()),
        };

        let p = load_profile_running(&runner, &paths, "colima-default")
            .await
            .unwrap();

        assert_eq!(p.hosts[0].port, 58096);
    }

    fn bastion_profile() -> Profile {
        let mut p = profile_with_hosts(vec![key_host("cp1")]);
        p.bastion = Some(crate::services::config::Bastion {
            name: "bastion".to_string(),
            address: "203.0.113.5".to_string(),
            port: 22,
            user: "ops".to_string(),
            identity_file: None,
        });
        p.kubeconfig = Some(crate::services::config::KubeconfigSource {
            remote_path: String::new(),
            control_plane: "cp1".to_string(),
            local_path: String::new(),
            context: "test".to_string(),
        });
        p
    }

    fn tunnel_test_paths(tag: &str) -> ClusterDeckPaths {
        let dir = std::env::temp_dir().join(format!(
            "clusterdeck-verify-tunnel-{tag}-{}",
            std::process::id()
        ));
        std::fs::remove_dir_all(&dir).ok();
        ClusterDeckPaths::at(dir)
    }

    #[tokio::test]
    async fn ensure_verify_tunnel_reports_missing_target_without_spawning() {
        let paths = tunnel_test_paths("missing");
        let manager = crate::services::tunnel::TunnelManager::new(std::sync::Arc::new(
            crate::services::tunnel::SystemPortProbe,
        ));
        let err = ensure_verify_tunnel(
            &manager,
            &NeverCalledRunner,
            &paths,
            &bastion_profile(),
            &paths.kubeconfig_file("test"),
        )
        .await
        .unwrap_err();
        assert!(err.contains("reconnect"), "{err}");
    }

    #[tokio::test]
    async fn ensure_verify_tunnel_reports_tunnel_start_failure() {
        let paths = tunnel_test_paths("failure");
        state::save_tunnel_target(
            &paths,
            "test",
            &crate::services::tunnel::TunnelTarget {
                host: "127.0.0.1".to_string(),
                port: 6443,
            },
        )
        .unwrap();
        let manager = crate::services::tunnel::TunnelManager::new(std::sync::Arc::new(
            crate::services::tunnel::SystemPortProbe,
        ));
        write_test_kubeconfig(&paths, "      certificate-authority-data: ZmFrZS1jYQ==");
        // AlwaysSucceedsRunner keeps the default `spawn_background`, which is unsupported.
        let runner = AlwaysSucceedsRunner {
            calls: AtomicUsize::new(0),
        };
        let err = ensure_verify_tunnel(
            &manager,
            &runner,
            &paths,
            &bastion_profile(),
            &paths.kubeconfig_file("test"),
        )
        .await
        .unwrap_err();
        assert!(err.contains("API tunnel failed"), "{err}");
        std::fs::remove_dir_all(&paths.base).ok();
    }

    fn tunnel_manager() -> crate::services::tunnel::TunnelManager {
        crate::services::tunnel::TunnelManager::new(std::sync::Arc::new(
            crate::services::tunnel::SystemPortProbe,
        ))
    }

    #[tokio::test]
    async fn restore_tunnels_skips_profiles_without_a_persisted_target() {
        let paths = tunnel_test_paths("restore-no-target");
        let mut profile = bastion_profile();
        profile.id = "test".into();
        store::upsert_profile(&paths, profile).unwrap();
        write_test_kubeconfig(&paths, "      certificate-authority-data: ZmFrZS1jYQ==");

        let results = restore_tunnels(&tunnel_manager(), &NeverCalledRunner, &paths).await;

        assert!(results.is_empty());
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn restore_tunnels_skips_profiles_without_a_kubeconfig_on_disk() {
        let paths = tunnel_test_paths("restore-no-kubeconfig");
        let mut profile = bastion_profile();
        profile.id = "test".into();
        store::upsert_profile(&paths, profile).unwrap();
        state::save_tunnel_target(
            &paths,
            "test",
            &crate::services::tunnel::TunnelTarget {
                host: "127.0.0.1".to_string(),
                port: 6443,
            },
        )
        .unwrap();

        let results = restore_tunnels(&tunnel_manager(), &NeverCalledRunner, &paths).await;

        assert!(results.is_empty());
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn restore_tunnels_attempts_a_profile_that_had_a_tunnel_and_reports_failure() {
        let paths = tunnel_test_paths("restore-attempt");
        let mut profile = bastion_profile();
        profile.id = "test".into();
        store::upsert_profile(&paths, profile).unwrap();
        state::save_tunnel_target(
            &paths,
            "test",
            &crate::services::tunnel::TunnelTarget {
                host: "127.0.0.1".to_string(),
                port: 6443,
            },
        )
        .unwrap();
        write_test_kubeconfig(&paths, "      certificate-authority-data: ZmFrZS1jYQ==");
        // The default `spawn_background` is unsupported, so the attempt fails -- which proves
        // it was made, and that the failure is reported instead of propagated.
        let runner = AlwaysSucceedsRunner {
            calls: AtomicUsize::new(0),
        };

        let results = restore_tunnels(&tunnel_manager(), &runner, &paths).await;

        assert_eq!(results.len(), 1);
        assert_eq!(results[0].0, "test");
        assert!(results[0]
            .1
            .as_ref()
            .unwrap_err()
            .contains("API tunnel failed"));
        std::fs::remove_dir_all(&paths.base).ok();
    }

    struct AllOpenProbe;

    #[async_trait]
    impl crate::services::tunnel::PortProbe for AllOpenProbe {
        fn is_bindable(&self, _port: u16) -> bool {
            true
        }
        async fn is_open(&self, _port: u16) -> bool {
            true
        }
    }

    struct AliveProcess;

    #[async_trait]
    impl crate::services::process::BackgroundProcess for AliveProcess {
        fn try_exit_status(&mut self) -> Option<i32> {
            None
        }
        fn pid(&self) -> Option<u32> {
            Some(4242)
        }
        async fn kill(&mut self) {}
        async fn stderr_tail(&mut self) -> String {
            String::new()
        }
    }

    /// Every ssh spawn succeeds and stays alive; `lsof` is unavailable (readiness then rests on
    /// the probe alone); other commands succeed with empty output.
    struct SpawnOkRunner {
        spawns: AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for SpawnOkRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            if bin == "lsof" {
                return Err("'lsof' executable not found".to_string());
            }
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            })
        }
        async fn spawn_background(
            &self,
            _bin: &str,
            _args: &[String],
        ) -> Result<Box<dyn crate::services::process::BackgroundProcess>, String> {
            self.spawns.fetch_add(1, Ordering::SeqCst);
            Ok(Box::new(AliveProcess))
        }
    }

    fn open_manager() -> crate::services::tunnel::TunnelManager {
        crate::services::tunnel::TunnelManager::new(std::sync::Arc::new(AllOpenProbe))
    }

    /// A restorable bastion profile: stored, with a persisted tunnel target and a pinned-TLS
    /// kubeconfig whose server port is `server_port`.
    fn seed_restorable(paths: &ClusterDeckPaths, id: &str, server_port: u16, tls: &str) {
        let mut profile = bastion_profile();
        profile.id = id.into();
        store::upsert_profile(paths, profile).unwrap();
        state::save_tunnel_target(
            paths,
            id,
            &crate::services::tunnel::TunnelTarget {
                host: "127.0.0.1".to_string(),
                port: 6443,
            },
        )
        .unwrap();
        paths.ensure_dirs().unwrap();
        std::fs::write(
            paths.kubeconfig_file(id),
            format!(
                "clusters:\n  - name: {id}\n    cluster:\n      server: https://127.0.0.1:{server_port}\n{tls}\ncontexts:\n  - name: {id}\n    context:\n      cluster: {id}\n      user: {id}\nusers:\n  - name: {id}\n    user:\n      token: t\n"
            ),
        )
        .unwrap();
    }

    const PINNED_TLS: &str = "      certificate-authority-data: ZmFrZS1jYQ==";

    #[tokio::test]
    async fn restore_tunnels_reports_retarget_then_no_change() {
        let paths = tunnel_test_paths("restore-retarget");
        // Port 1 is outside the tunnel port range, so the first restore must retarget.
        seed_restorable(&paths, "cdtest-ret", 1, PINNED_TLS);
        let runner = SpawnOkRunner {
            spawns: AtomicUsize::new(0),
        };

        let first = restore_tunnels(&open_manager(), &runner, &paths).await;
        assert!(matches!(first[0].1, Ok(true)), "{:?}", first[0].1);

        // Same profile id picks the same preferred port, so nothing changes the second time.
        let second = restore_tunnels(&open_manager(), &runner, &paths).await;
        assert!(matches!(second[0].1, Ok(false)), "{:?}", second[0].1);
        std::fs::remove_dir_all(&paths.base).ok();
    }

    fn reconcile_kubeconfig(id: &str, server: &str) -> String {
        format!(
            "apiVersion: v1\nkind: Config\ncurrent-context: {id}\nclusters:\n  - name: {id}\n    cluster:\n      server: {server}\n{PINNED_TLS}\ncontexts:\n  - name: {id}\n    context:\n      cluster: {id}\n      user: {id}\nusers:\n  - name: {id}\n    user:\n      token: t\n"
        )
    }

    /// Stored kubeconfig at `stored_port`; returns (paths, fake user config path, bak dir).
    fn reconcile_fixture(
        tag: &str,
        stored_port: u16,
        user_yaml: Option<String>,
    ) -> (ClusterDeckPaths, std::path::PathBuf, std::path::PathBuf) {
        let paths = tunnel_test_paths(tag);
        paths.ensure_dirs().unwrap();
        std::fs::write(
            paths.kubeconfig_file("cdtest-rec"),
            reconcile_kubeconfig("cdtest-rec", &format!("https://127.0.0.1:{stored_port}")),
        )
        .unwrap();
        let user = paths.base.join("fake-home").join(".kube").join("config");
        if let Some(y) = user_yaml {
            std::fs::create_dir_all(user.parent().unwrap()).unwrap();
            std::fs::write(&user, y).unwrap();
        }
        let bak = paths.base.join("fake-home").join(".kube").join("bak");
        (paths, user, bak)
    }

    fn server_in(path: &Path, id: &str) -> String {
        let v: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        v["clusters"]
            .as_sequence()
            .unwrap()
            .iter()
            .find(|c| c["name"].as_str() == Some(id))
            .unwrap()["cluster"]["server"]
            .as_str()
            .unwrap()
            .to_string()
    }

    #[tokio::test]
    async fn reconcile_merges_when_user_config_has_a_stale_port() {
        let stale = reconcile_kubeconfig("cdtest-rec", "https://127.0.0.1:1111");
        let (paths, user, bak) = reconcile_fixture("rec-stale", 2222, Some(stale));
        let mut profile = bastion_profile();
        profile.id = "cdtest-rec".into();

        let err = reconcile_user_kubeconfig_at(&paths, &profile, &user, &bak).await;
        assert!(err.is_none(), "{err:?}");
        assert_eq!(server_in(&user, "cdtest-rec"), "https://127.0.0.1:2222");
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn reconcile_keeps_the_users_selected_context() {
        let stale = reconcile_kubeconfig("cdtest-rec", "https://127.0.0.1:1111")
            .replace("current-context: cdtest-rec", "current-context: cdtest-b");
        let (paths, user, bak) = reconcile_fixture("rec-ctx", 2222, Some(stale));
        let mut profile = bastion_profile();
        profile.id = "cdtest-rec".into();

        assert!(reconcile_user_kubeconfig_at(&paths, &profile, &user, &bak)
            .await
            .is_none());
        assert_eq!(server_in(&user, "cdtest-rec"), "https://127.0.0.1:2222");
        let v: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(&user).unwrap()).unwrap();
        assert_eq!(v["current-context"].as_str(), Some("cdtest-b"));
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn reconcile_reports_a_corrupt_user_config_without_writing() {
        let (paths, user, bak) =
            reconcile_fixture("rec-corrupt", 2222, Some("clusters: [unclosed".into()));
        let mut profile = bastion_profile();
        profile.id = "cdtest-rec".into();

        let err = reconcile_user_kubeconfig_at(&paths, &profile, &user, &bak)
            .await
            .expect("corrupt user config must be reported");
        assert!(err.contains("cannot parse"), "{err}");
        assert_eq!(
            std::fs::read_to_string(&user).unwrap(),
            "clusters: [unclosed"
        );
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn reconcile_leaves_a_matching_user_config_untouched() {
        let same = reconcile_kubeconfig("cdtest-rec", "https://127.0.0.1:2222");
        let (paths, user, bak) = reconcile_fixture("rec-same", 2222, Some(same.clone()));
        let mut profile = bastion_profile();
        profile.id = "cdtest-rec".into();

        assert!(reconcile_user_kubeconfig_at(&paths, &profile, &user, &bak)
            .await
            .is_none());
        assert_eq!(std::fs::read_to_string(&user).unwrap(), same);
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn reconcile_ignores_a_profile_absent_from_the_user_config() {
        let other = reconcile_kubeconfig("cdtest-other", "https://127.0.0.1:1111");
        let (paths, user, bak) = reconcile_fixture("rec-absent", 2222, Some(other.clone()));
        let mut profile = bastion_profile();
        profile.id = "cdtest-rec".into();

        assert!(reconcile_user_kubeconfig_at(&paths, &profile, &user, &bak)
            .await
            .is_none());
        assert_eq!(std::fs::read_to_string(&user).unwrap(), other);

        // No user config file at all must not create one.
        let (paths2, user2, bak2) = reconcile_fixture("rec-nofile", 2222, None);
        assert!(
            reconcile_user_kubeconfig_at(&paths2, &profile, &user2, &bak2)
                .await
                .is_none()
        );
        assert!(!user2.exists());
        std::fs::remove_dir_all(&paths.base).ok();
        std::fs::remove_dir_all(&paths2.base).ok();
    }

    #[tokio::test]
    async fn restore_tunnels_continues_after_a_profile_fails() {
        let paths = tunnel_test_paths("restore-multi");
        // "cdtest-aaa" has no pinned TLS, so the guarded path refuses it; "cdtest-bbb" must still be tried.
        seed_restorable(&paths, "cdtest-aaa", 1, "");
        seed_restorable(&paths, "cdtest-bbb", 1, PINNED_TLS);
        let runner = SpawnOkRunner {
            spawns: AtomicUsize::new(0),
        };

        let results = restore_tunnels(&open_manager(), &runner, &paths).await;

        assert_eq!(results.len(), 2);
        let by_id: std::collections::HashMap<_, _> =
            results.iter().map(|(id, r)| (id.as_str(), r)).collect();
        assert!(by_id["cdtest-aaa"].is_err());
        assert!(matches!(by_id["cdtest-bbb"], Ok(true)));
        assert_eq!(runner.spawns.load(Ordering::SeqCst), 1);
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn restore_tunnels_skips_a_profile_without_a_bastion() {
        let paths = tunnel_test_paths("restore-no-bastion");
        seed_restorable(&paths, "cdtest-ret", 1, PINNED_TLS);
        let mut profile = bastion_profile();
        profile.id = "cdtest-ret".into();
        profile.bastion = None;
        store::upsert_profile(&paths, profile).unwrap();

        let results = restore_tunnels(&open_manager(), &NeverCalledRunner, &paths).await;

        assert!(results.is_empty());
        std::fs::remove_dir_all(&paths.base).ok();
    }

    fn write_test_kubeconfig(paths: &ClusterDeckPaths, tls_lines: &str) {
        paths.ensure_dirs().unwrap();
        std::fs::write(
            paths.kubeconfig_file("test"),
            format!(
                "clusters:\n  - name: test\n    cluster:\n      server: https://127.0.0.1:16500\n{tls_lines}\ncontexts:\n  - name: test\n    context:\n      cluster: test\n      user: test\nusers:\n  - name: test\n    user:\n      token: t\n"
            ),
        )
        .unwrap();
    }

    #[tokio::test]
    async fn ensure_verify_tunnel_never_spawns_for_unpinned_or_insecure_kubeconfig() {
        for (name, tls) in [
            (
                "insecure",
                "      certificate-authority-data: ZmFrZS1jYQ==\n      insecure-skip-tls-verify: yes",
            ),
            ("noca", "      tls-server-name: 127.0.0.1"),
        ] {
            let paths = tunnel_test_paths(name);
            state::save_tunnel_target(
                &paths,
                "test",
                &crate::services::tunnel::TunnelTarget {
                    host: "127.0.0.1".to_string(),
                    port: 6443,
                },
            )
            .unwrap();
            write_test_kubeconfig(&paths, tls);
            let manager = crate::services::tunnel::TunnelManager::new(std::sync::Arc::new(
                crate::services::tunnel::SystemPortProbe,
            ));
            let err = ensure_verify_tunnel(
                &manager,
                &NeverCalledRunner,
                &paths,
                &bastion_profile(),
                &paths.kubeconfig_file("test"),
            )
            .await
            .unwrap_err();
            assert!(err.contains("API tunnel refused"), "{name}: {err}");
            std::fs::remove_dir_all(&paths.base).ok();
        }
    }

    struct MockDiscoveryRunner {
        service_json: String,
        ingress_json: String,
        hosts_path: Option<PathBuf>,
    }

    #[async_trait]
    impl CommandRunner for MockDiscoveryRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            if bin == "osascript" {
                if let Some(script) = args.get(1) {
                    if let Some(start) = script.find("/bin/cp -P '") {
                        let rest = &script[start + 12..];
                        if let Some(end) = rest.find('\'') {
                            let src = &rest[..end];
                            if let Ok(content) = std::fs::read_to_string(src) {
                                if let Some(target) = &self.hosts_path {
                                    let _ = std::fs::write(target, content);
                                }
                            }
                        }
                    }
                }
                return Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: String::new(),
                    success: true,
                });
            }
            let last = args.last().map(String::as_str).unwrap_or("");
            if last.ends_with("/api/v1/services") {
                Ok(CommandOutput {
                    stdout: self.service_json.clone(),
                    stderr: String::new(),
                    success: true,
                })
            } else if last.ends_with("/ingresses") {
                if self.ingress_json.is_empty() {
                    Ok(CommandOutput {
                        stdout: String::new(),
                        stderr: "error".into(),
                        success: false,
                    })
                } else {
                    Ok(CommandOutput {
                        stdout: self.ingress_json.clone(),
                        stderr: String::new(),
                        success: true,
                    })
                }
            } else {
                Ok(CommandOutput {
                    stdout: r#"{"items":[]}"#.into(),
                    stderr: String::new(),
                    success: true,
                })
            }
        }
    }

    #[tokio::test]
    async fn scan_failure_path_returns_warning_when_dns_or_cache_fails() {
        let paths = temp_paths("scan-fail");
        let mut p = profile_with_hosts(vec![key_host("cp1")]);
        p.id = "scan-test".into();
        store::upsert_profile(&paths, p).unwrap();
        paths.ensure_dirs().unwrap();
        std::fs::write(
            paths.kubeconfig_file("scan-test"),
            "clusters:\n- cluster:\n    server: https://127.0.0.1:6443\n",
        )
        .unwrap();

        let runner = MockDiscoveryRunner {
            service_json: r#"{"items":[]}"#.into(),
            ingress_json: r#"{"items":[]}"#.into(),
            hosts_path: None,
        };

        // 1. DNS environment resolution failure propagates warning
        let res1 = discover_cluster_endpoints_internal(
            &runner,
            &paths,
            Err("simulated dns error".to_string()),
            "scan-test",
        )
        .await
        .unwrap();
        assert!(res1.warning.is_some());
        assert!(res1.warning.unwrap().contains("simulated dns error"));

        // 2. Cache path write failure propagates warning
        let unwriteable_cache = std::path::PathBuf::from("/dev/null/impossible/endpoints.json");
        let res2 = discover_cluster_endpoints_internal(
            &runner,
            &paths,
            Ok(unwriteable_cache),
            "scan-test",
        )
        .await
        .unwrap();
        assert!(res2.warning.is_some());
        assert!(res2
            .warning
            .unwrap()
            .contains("failed to update endpoint cache"));

        // 3. Scan command failure for nonexistent profile
        let res3 = discover_cluster_endpoints_cmd("nonexistent-profile-xyz".into()).await;
        assert!(res3.is_err());

        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test]
    async fn hosts_sync_partial_discovery_preserves_last_known_records() {
        let paths = temp_paths("hosts-partial");
        let mut p = profile_with_hosts(vec![key_host("cp1")]);
        p.id = "hosts-test".into();
        p.host_mapping = crate::services::config::HostMapping::Hosts;
        store::upsert_profile(&paths, p.clone()).unwrap();
        paths.ensure_dirs().unwrap();
        std::fs::write(
            paths.kubeconfig_file("hosts-test"),
            "clusters:\n- cluster:\n    server: https://127.0.0.1:6443\n",
        )
        .unwrap();

        let hosts_file = paths.base.join("hosts_test_file");
        // Initial hosts block has an existing ingress endpoint: api.lab.example.internal
        let initial_block =
            "# >>> ClusterDeck BEGIN (profile: hosts-test) >>>\n192.0.2.10 cp1.hosts-test.clusterdeck.local\n# Discovered cluster endpoints (Ingress, APISIX, etc.)\n192.0.2.60 api.lab.example.internal\n# <<< ClusterDeck END (profile: hosts-test) <<<\n";
        std::fs::write(&hosts_file, initial_block).unwrap();

        // Runner where services query succeeds with a new svc endpoint, but ingress query fails
        let runner = MockDiscoveryRunner {
            service_json: r#"{
                "items": [{
                    "metadata": {"name": "my-svc", "namespace": "default", "annotations": {"external-dns.alpha.kubernetes.io/hostname": "svc.lab.example.internal"}},
                    "spec": {"type": "LoadBalancer"},
                    "status": {"loadBalancer": {"ingress": [{"ip": "192.0.2.50"}]}}
                }]
            }"#.into(),
            ingress_json: String::new(), // causes ingress failure
            hosts_path: Some(hosts_file.clone()),
        };

        let res = sync_hosts_file_with_deps(&runner, &paths, &hosts_file, "hosts-test")
            .await
            .unwrap();

        assert!(!res.success);
        assert!(res
            .warning
            .as_ref()
            .unwrap()
            .contains("keeping last known records"));
        let hosts_content = std::fs::read_to_string(&hosts_file).unwrap();

        // Must keep the old ingress endpoint from previous hosts block AND include the new service endpoint
        assert!(
            hosts_content.contains("192.0.2.60 api.lab.example.internal"),
            "hosts content missing preserved ingress endpoint: {hosts_content}"
        );
        assert!(
            hosts_content.contains("192.0.2.50 svc.lab.example.internal"),
            "hosts content missing new service endpoint: {hosts_content}"
        );
        assert_eq!(res.endpoints_count, 2);
        // D3: the legacy `.clusterdeck.local` node alias must not be carried over as an endpoint.
        assert!(
            !hosts_content.contains("cp1.hosts-test.clusterdeck.local"),
            "legacy alias survived: {hosts_content}"
        );

        std::fs::remove_dir_all(&paths.base).ok();
    }

    struct HungDiscoveryRunner {
        calls: Mutex<Vec<String>>,
    }

    #[async_trait]
    impl CommandRunner for HungDiscoveryRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            self.calls.lock().unwrap().push(bin.to_string());
            std::future::pending().await
        }
    }

    fn green_status() -> VerificationResult {
        VerificationResult {
            ssh: true,
            kubeconfig: true,
            kubernetes: true,
            node_count: Some(1),
            kubernetes_version: Some("v1".into()),
            api_endpoint: None,
            last_verified: None,
            recreated: None,
        }
    }

    fn assert_down(paths: &ClusterDeckPaths, id: &str) {
        let s = state::get_status(paths, id).unwrap().unwrap();
        assert!(!s.ssh && !s.kubeconfig && !s.kubernetes, "{s:?}");
    }

    fn seed_green(paths: &ClusterDeckPaths) {
        store::upsert_profile(paths, runtime_profile()).unwrap();
        state::save_status(paths, "colima-default", green_status()).unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn refresh_timeout_errors_without_ssh_and_persists_down() {
        let paths = temp_paths("hung-refresh");
        seed_green(&paths);
        let runner = HungDiscoveryRunner {
            calls: Mutex::new(Vec::new()),
        };

        let err = probe_profile_hosts_with_deps(&runner, &paths, "colima-default", None)
            .await
            .unwrap_err();

        assert!(err.contains("could not re-resolve"), "{err}");
        assert!(err.contains("within 30s"), "{err}");
        let calls = runner.calls.lock().unwrap();
        assert!(calls.iter().all(|b| b == "colima"), "{calls:?}");
        assert_down(&paths, "colima-default");
    }

    #[tokio::test]
    async fn stopped_vm_persists_down_for_connect_and_verify() {
        let paths = temp_paths("down-stopped");
        seed_green(&paths);
        let runner = StateRunner {
            status: "Stopped",
            calls: Mutex::new(Vec::new()),
        };
        assert!(load_profile_or_mark_down(&runner, &paths, "colima-default")
            .await
            .is_err());
        assert_down(&paths, "colima-default");

        seed_green(&paths);
        let verified = load_profile_for_verify(&runner, &paths, "colima-default")
            .await
            .unwrap();
        assert!(verified.is_err());
        assert_down(&paths, "colima-default");
        assert!(runner.calls.lock().unwrap().iter().all(|b| b == "colima"));
    }

    #[tokio::test]
    async fn all_hosts_unreachable_persists_down_but_an_unchecked_password_host_does_not() {
        struct Refused;
        #[async_trait]
        impl CommandRunner for Refused {
            async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
                Err("connection refused".to_string())
            }
        }
        let paths = temp_paths("down-unreachable");
        for (host, expect_ssh) in [(key_host("a"), false), (password_host("a"), true)] {
            let mut p = profile_with_hosts(vec![host]);
            p.id = "plain".to_string();
            store::upsert_profile(&paths, p).unwrap();
            state::save_status(&paths, "plain", green_status()).unwrap();

            probe_profile_hosts_with_deps(&Refused, &paths, "plain", None)
                .await
                .unwrap();

            let s = state::get_status(&paths, "plain").unwrap().unwrap();
            assert_eq!(s.ssh, expect_ssh, "{s:?}");
        }
    }

    #[tokio::test]
    async fn refresh_surfaces_ssh_config_write_failure_and_does_not_persist_the_port() {
        let paths = temp_paths("conf-fail");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        // A directory where the conf file belongs makes the write fail.
        std::fs::create_dir_all(paths.ssh_conf("colima-default")).unwrap();
        let runner = MidFlightRunner { mutate: || {} };

        let err = load_profile_fresh(&runner, &paths, "colima-default")
            .await
            .unwrap_err();

        assert!(err.contains("SSH config could not be rewritten"), "{err}");
        assert_eq!(
            store::get_profile(&paths, "colima-default").unwrap().hosts[0].port,
            22
        );
    }

    #[tokio::test]
    async fn sync_hosts_file_refuses_a_stopped_vm() {
        let paths = temp_paths("sync-stopped");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        let runner = StateRunner {
            status: "Stopped",
            calls: Mutex::new(Vec::new()),
        };

        let err =
            sync_hosts_file_with_deps(&runner, &paths, &paths.base.join("hosts"), "colima-default")
                .await
                .unwrap_err();

        assert!(err.contains("is Stopped"), "{err}");
    }

    #[tokio::test]
    async fn password_host_behind_a_bastion_is_not_checked_so_not_marked_down() {
        let paths = temp_paths("down-bastion-password");
        let mut p = profile_with_hosts(vec![password_host("a")]);
        p.id = "plain".to_string();
        p.bastion = Some(crate::services::config::Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        });
        store::upsert_profile(&paths, p).unwrap();
        state::save_status(&paths, "plain", green_status()).unwrap();
        let runner = StateRunner {
            status: "Running",
            calls: Mutex::new(Vec::new()),
        };

        let results = probe_profile_hosts_with_deps(&runner, &paths, "plain", Some("irrelevant"))
            .await
            .unwrap();

        assert!(!results[0].reachable);
        assert!(runner.calls.lock().unwrap().is_empty());
        assert!(state::get_status(&paths, "plain").unwrap().unwrap().ssh);
    }

    #[tokio::test]
    async fn local_refresh_failure_keeps_the_stored_status() {
        let paths = temp_paths("local-fail");
        seed_green(&paths);
        std::fs::create_dir_all(paths.ssh_conf("colima-default")).unwrap();
        let runner = MidFlightRunner { mutate: || {} };

        let err = load_profile_or_mark_down(&runner, &paths, "colima-default")
            .await
            .unwrap_err();
        assert!(err.contains("SSH config could not be rewritten"), "{err}");
        assert!(load_profile_for_verify(&runner, &paths, "colima-default")
            .await
            .is_err());

        let s = state::get_status(&paths, "colima-default")
            .unwrap()
            .unwrap();
        assert!(s.ssh && s.kubeconfig && s.kubernetes, "{s:?}");
    }

    #[test]
    fn mark_down_keeps_a_status_verified_after_the_call_started() {
        let paths = temp_paths("down-newer");
        store::upsert_profile(&paths, runtime_profile()).unwrap();
        let since = Utc::now();
        let at = |offset: i64| VerificationResult {
            last_verified: Some((since + chrono::Duration::seconds(offset)).to_rfc3339()),
            ..green_status()
        };

        state::save_status(&paths, "colima-default", at(1)).unwrap();
        mark_profile_down(&paths, "colima-default", since).unwrap();
        assert!(
            state::get_status(&paths, "colima-default")
                .unwrap()
                .unwrap()
                .ssh
        );

        state::save_status(&paths, "colima-default", at(-1)).unwrap();
        mark_profile_down(&paths, "colima-default", since).unwrap();
        assert_down(&paths, "colima-default");
    }

    fn password_host_behind_bastion() -> Profile {
        let mut profile: Profile = serde_yaml::from_str(
            "id: unchecked\nname: u\nhosts:\n- name: h\n  address: 192.0.2.5\n  user: u\n  \
             identity_file: null\n  auth: password\nbastion:\n  name: b\n  address: 198.51.100.1\n  \
             port: 22\n  user: u\n  identity_file: null\nbootstrap:\n  enabled: false\n  \
             retries: 1\n  retry_delay_secs: 1\nkubeconfig: null\n",
        )
        .unwrap();
        profile.hosts[0].auth = AuthMode::Password;
        profile
    }

    /// A dead host: every ssh takes ConnectTimeout and fails, or never returns.
    struct DeadHostRunner {
        hang: bool,
        calls: Mutex<Vec<String>>,
    }

    #[async_trait]
    impl CommandRunner for DeadHostRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            self.calls.lock().unwrap().push(bin.to_string());
            if self.hang {
                std::future::pending::<()>().await;
            }
            tokio::time::sleep(Duration::from_secs(5)).await;
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: "ssh: connect to host 192.0.2.10 port 22: Operation timed out".into(),
                success: false,
            })
        }
    }

    async fn connect_dead_host(id: &str, hang: bool) {
        let paths = temp_paths(id);
        let mut profile = runtime_profile();
        profile.id = id.into();
        profile.local_runtime = None;
        profile.host_mapping = crate::services::config::HostMapping::Hosts;
        profile.bootstrap.enabled = true;
        profile.bootstrap.retries = 10;
        profile.kubeconfig = Some(crate::services::config::KubeconfigSource {
            control_plane: profile.hosts[0].name.clone(),
            remote_path: "/etc/kubernetes/admin.conf".into(),
            local_path: String::new(),
            context: "c".into(),
        });
        store::upsert_profile(&paths, profile).unwrap();
        let hosts_path = paths.base.join("hosts");
        std::fs::write(&hosts_path, "127.0.0.1 localhost\n").unwrap();
        let runner = DeadHostRunner {
            hang,
            calls: Mutex::new(Vec::new()),
        };
        let deps = ConnectDeps {
            runner: &runner,
            paths: &paths,
            home_ssh_config: Ok(paths.base.join("ssh_config")),
            hosts_path: &hosts_path,
        };

        let start = tokio::time::Instant::now();
        let result = connect_profile_with_deps(&deps, id.into(), Some("pw".into()), None)
            .await
            .unwrap();

        let elapsed = start.elapsed();
        assert!(elapsed <= Duration::from_secs(35), "{elapsed:?}");
        assert!(!result.hosts[0].reachable);
        // Only the SSH probe ran: no bootstrap, fetch, verify, discovery or hosts write.
        let calls = runner.calls.lock().unwrap().clone();
        assert!(calls.iter().all(|bin| bin == "ssh"), "{calls:?}");
        assert!(calls.len() <= 2, "{calls:?}");
        assert_eq!(
            std::fs::read_to_string(&hosts_path).unwrap(),
            "127.0.0.1 localhost\n"
        );
        let events = progress::snapshot(id, 0).events;
        let dns: Vec<_> = events.iter().filter(|e| e.step == Step::Dns).collect();
        assert_eq!(dns.len(), 1, "{dns:?}");
        assert_eq!(dns[0].message, "skipped: no reachable host");
        std::fs::remove_dir_all(&paths.base).ok();
    }

    /// SSH rejects the login while the API server answers from the stored kubeconfig.
    struct AuthFailureRunner {
        calls: Mutex<Vec<String>>,
    }

    #[async_trait]
    impl CommandRunner for AuthFailureRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            self.calls.lock().unwrap().push(bin.to_string());
            Ok(match bin {
                "ssh" => CommandOutput {
                    stdout: String::new(),
                    stderr: "u@192.0.2.10: Permission denied (publickey).".into(),
                    success: false,
                },
                _ => CommandOutput {
                    stdout: r#"{"items":[{"status":{"nodeInfo":{"kubeletVersion":"v1.0.0"}}}]}"#
                        .into(),
                    stderr: String::new(),
                    success: true,
                },
            })
        }
    }

    #[tokio::test]
    async fn connect_with_an_auth_failure_and_a_verified_cluster_keeps_name_mapping() {
        let id = "auth-failure-verified";
        let paths = temp_paths(id);
        let mut profile = runtime_profile();
        profile.id = id.into();
        profile.local_runtime = None;
        // Hosts mode: the local-DNS refresh returns before touching the system.
        profile.host_mapping = crate::services::config::HostMapping::Hosts;
        profile.bootstrap.enabled = false;
        profile.bootstrap.retries = 1;
        // Kubeconfig-only verification: the stored file is usable without an SSH fetch.
        profile.kubeconfig = None;
        store::upsert_profile(&paths, profile).unwrap();
        std::fs::create_dir_all(paths.kubeconfig_file(id).parent().unwrap()).unwrap();
        std::fs::write(paths.kubeconfig_file(id), "clusters: []\n").unwrap();
        let hosts_path = paths.base.join("hosts");
        std::fs::write(&hosts_path, "127.0.0.1 localhost\n").unwrap();
        let runner = AuthFailureRunner {
            calls: Mutex::new(Vec::new()),
        };
        let deps = ConnectDeps {
            runner: &runner,
            paths: &paths,
            home_ssh_config: Ok(paths.base.join("ssh_config")),
            hosts_path: &hosts_path,
        };

        let result = connect_profile_with_deps(&deps, id.into(), None, None)
            .await
            .unwrap();

        assert!(!result.hosts[0].reachable);
        assert!(result.verification.kubernetes, "{:?}", result.errors);
        // The privileged hosts write was attempted through the runner.
        let calls = runner.calls.lock().unwrap().clone();
        assert!(calls.iter().any(|bin| bin == "osascript"), "{calls:?}");
        let events = progress::snapshot(id, 0).events;
        assert!(events
            .iter()
            .filter(|e| e.step == Step::Dns)
            .all(|e| e.message != "skipped: no reachable host"));
        assert!(events
            .iter()
            .any(|e| e.step == Step::Dns && e.state == State::Ok));
        std::fs::remove_dir_all(&paths.base).ok();
    }

    #[tokio::test(start_paused = true)]
    async fn connect_on_a_dead_host_is_bounded_and_skips_discovery_and_dns() {
        connect_dead_host("dead-host-timeout", false).await;
        connect_dead_host("dead-host-hung", true).await;
    }

    #[test]
    fn connect_does_not_persist_down_for_a_host_it_never_contacted() {
        let mut profile = password_host_behind_bastion();
        // Behind a bastion a password probe is refused, with or without a password.
        assert!(!connect_status_is_conclusive(&profile, Some("x"), false));
        assert!(!connect_status_is_conclusive(&profile, None, false));
        assert!(connect_status_is_conclusive(&profile, None, true));
        profile.bastion = None;
        assert!(connect_status_is_conclusive(&profile, Some("x"), false));
        assert!(!connect_status_is_conclusive(&profile, None, false));
        profile.hosts[0].auth = AuthMode::Key;
        assert!(connect_status_is_conclusive(&profile, None, false));
    }

    #[tokio::test]
    async fn probe_emits_resolve_and_ssh_progress_then_goes_inactive() {
        let dir = std::env::temp_dir().join(format!("cd-progress-probe-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        let paths = ClusterDeckPaths::at(dir.clone());
        let mut profile = password_host_behind_bastion();
        profile.id = "progress-probe".into();
        profile.bastion = None;
        profile.hosts[0].auth = AuthMode::Key;
        store::upsert_profile(&paths, profile).unwrap();
        let runner = AlwaysSucceedsRunner {
            calls: AtomicUsize::new(0),
        };

        probe_profile_hosts_with_deps(&runner, &paths, "progress-probe", Some("hunter2"))
            .await
            .unwrap();

        let log = get_connect_progress("progress-probe".into(), 0)
            .await
            .unwrap();
        assert!(!log.active);
        let steps: Vec<_> = log.events.iter().map(|e| (e.step, e.state)).collect();
        assert_eq!(
            steps,
            [
                (Step::Resolve, State::Running),
                (Step::Resolve, State::Ok),
                (Step::Ssh, State::Running),
                (Step::Ssh, State::Ok),
            ]
        );
        assert!(log.events[2].message.contains("h (192.0.2.5:22)"));
        assert!(log.events.iter().all(|e| !e.message.contains("hunter2")));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn progress_never_carries_the_password_even_if_stderr_echoes_it() {
        struct Echo;
        #[async_trait]
        impl CommandRunner for Echo {
            async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
                Err("password probe must pass an env".to_string())
            }
            async fn run_with_env(
                &self,
                _bin: &str,
                args: &[String],
                env: &[(String, String)],
            ) -> Result<CommandOutput, String> {
                Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: format!("denied: {args:?} {env:?}"),
                    success: false,
                })
            }
        }
        let paths = temp_paths("progress-echo");
        let mut profile = profile_with_hosts(vec![password_host("a")]);
        profile.id = "progress-echo".into();
        store::upsert_profile(&paths, profile).unwrap();

        let results =
            probe_profile_hosts_with_deps(&Echo, &paths, "progress-echo", Some("hunter2"))
                .await
                .unwrap();

        let log = get_connect_progress("progress-echo".into(), 0)
            .await
            .unwrap();
        assert!(log.events.iter().any(|e| e.message.contains("denied")));
        assert!(log.events.iter().all(|e| !e.message.contains("hunter2")));
        assert!(!results[0].detail.contains("hunter2"));
    }

    #[test]
    fn connect_saves_a_real_verification_when_no_host_could_be_checked() {
        let paths = temp_paths("settle");
        let profile = password_host_behind_bastion();
        let verified = |kubeconfig, kubernetes| VerificationResult {
            kubeconfig,
            kubernetes,
            ssh: false,
            ..green_status()
        };
        let saved = || state::get_status(&paths, "unchecked").unwrap().unwrap();

        // Nothing verified and nothing checked: the stored status stays.
        state::save_status(&paths, "unchecked", green_status()).unwrap();
        let mut result = verified(false, false);
        settle_connect_status(&paths, &profile, None, false, &mut result);
        assert!(saved().kubernetes && saved().kubeconfig);

        // A failed API verification is saved; `ssh` keeps the cached value.
        let mut result = verified(true, false);
        settle_connect_status(&paths, &profile, None, false, &mut result);
        assert!(result.ssh && saved().ssh);
        assert!(!saved().kubernetes);

        state::delete_status(&paths, "unchecked").unwrap();
        let mut result = verified(true, true);
        settle_connect_status(&paths, &profile, None, false, &mut result);
        assert!(!saved().ssh && saved().kubernetes);

        // Every host checked and none reachable is a real "down".
        let mut checked = profile.clone();
        checked.hosts[0].auth = AuthMode::Key;
        state::save_status(&paths, "unchecked", green_status()).unwrap();
        let mut result = verified(false, false);
        settle_connect_status(&paths, &checked, None, false, &mut result);
        assert!(!saved().ssh);
    }

    #[test]
    fn connect_returns_the_persisted_recreate_notice() {
        let paths = temp_paths("settle-notice");
        let profile = password_host_behind_bastion();
        let notice = RecreateNotice {
            detected_at: Utc::now().to_rfc3339(),
            healed: vec!["SSH host key for cp1 changed — re-trusted".into()],
        };
        let previous = VerificationResult {
            recreated: Some(notice.clone()),
            ..green_status()
        };
        state::save_status(&paths, "unchecked", previous).unwrap();

        let mut result = green_status();
        settle_connect_status(&paths, &profile, None, true, &mut result);
        let saved = state::get_status(&paths, "unchecked").unwrap().unwrap();
        assert_eq!(result.recreated, Some(notice));
        assert_eq!(result.recreated, saved.recreated);
        std::fs::remove_dir_all(&paths.base).ok();
    }
}
