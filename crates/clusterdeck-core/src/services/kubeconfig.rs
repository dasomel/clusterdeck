#![allow(dead_code)]

use crate::services::config::Profile;
use crate::services::paths::ClusterDeckPaths;
use crate::services::process::CommandRunner;
use serde::Serialize;
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;

#[derive(Debug, Clone, Serialize)]
pub struct KubeconfigSummary {
    pub cluster_name: String,
    pub context_name: String,
    pub local_path: String,
    /// Why the bastion API tunnel could not be established (ADR-0009). Non-fatal: the
    /// kubeconfig was still written with the direct endpoint. Not sent to the frontend; Connect
    /// folds it into `ConnectionResult.errors`.
    #[serde(skip)]
    pub tunnel_error: Option<String>,
}

const CANDIDATE_KUBECONFIG_PATHS: [&str; 6] = [
    "/etc/rancher/k3s/k3s.yaml",
    "/etc/rancher/rke2/rke2.yaml",
    "/etc/kubernetes/admin.conf",
    "/var/lib/k0s/pki/admin.conf",
    "~/.kube/config",
    "/var/lib/microk8s/credentials/client.config",
];

pub fn is_valid_kubeconfig_yaml(content: &str) -> bool {
    let trimmed = content.trim();
    if trimmed.is_empty() {
        return false;
    }
    if let Ok(val) = serde_yaml::from_str::<serde_yaml::Value>(trimmed) {
        val.get("clusters").and_then(|v| v.as_sequence()).is_some()
            && val.get("users").and_then(|v| v.as_sequence()).is_some()
            && val.get("contexts").and_then(|v| v.as_sequence()).is_some()
    } else {
        false
    }
}

/// Candidate selection needs more than YAML shape: a placeholder with `user: {}` cannot
/// authenticate, and normalizing it would hide a usable kubeconfig at a later path.
pub(crate) fn validate_fetched_kubeconfig(content: &str) -> Result<(), &'static str> {
    if !is_valid_kubeconfig_yaml(content) {
        return Err("not a kubeconfig document");
    }
    let val: serde_yaml::Value = serde_yaml::from_str(content).map_err(|_| "invalid YAML")?;
    let clusters = val["clusters"].as_sequence().ok_or("missing clusters")?;
    let contexts = val["contexts"].as_sequence().ok_or("missing contexts")?;
    let users = val["users"].as_sequence().ok_or("missing users")?;
    if clusters.len() != 1 || contexts.len() != 1 || users.len() != 1 {
        return Err("expected one cluster, context and user");
    }
    let cluster_name = clusters[0]["name"].as_str().ok_or("cluster has no name")?;
    let user_name = users[0]["name"].as_str().ok_or("user has no name")?;
    let context_name = contexts[0]["name"].as_str().ok_or("context has no name")?;
    if val["current-context"].as_str() != Some(context_name)
        || contexts[0]["context"]["cluster"].as_str() != Some(cluster_name)
        || contexts[0]["context"]["user"].as_str() != Some(user_name)
    {
        return Err("current context does not reference the cluster and user");
    }
    if clusters[0]["cluster"]["server"]
        .as_str()
        .is_none_or(|server| server.trim().is_empty())
    {
        return Err("cluster has no API server");
    }
    let user = &users[0]["user"];
    let present = |key: &str| {
        user.get(key).is_some_and(|v| {
            v.as_str().is_some_and(|s| !s.trim().is_empty())
                || v.as_mapping().is_some_and(|m| !m.is_empty())
        })
    };
    if !(present("token")
        || present("tokenFile")
        || (present("username") && present("password"))
        || (present("client-certificate-data") && present("client-key-data"))
        || (present("client-certificate") && present("client-key"))
        || present("exec")
        || present("auth-provider"))
    {
        return Err("referenced user has no authentication configuration");
    }
    Ok(())
}

/// Reads `path`, parses it as YAML, and returns its `current-context` value. Returns `None` on
/// any I/O/parse failure or when the field is absent or empty, so callers can fall back.
pub fn read_current_context(path: &std::path::Path) -> Option<String> {
    let raw = std::fs::read_to_string(path).ok()?;
    let val: serde_yaml::Value = serde_yaml::from_str(&raw).ok()?;
    let ctx = val.get("current-context")?.as_str()?;
    if ctx.is_empty() {
        return None;
    }
    Some(ctx.to_string())
}

/// Rewrites `server_url`'s host to `target_address` when (and only when) the URL's host is
/// EXACTLY `127.0.0.1` or `localhost`. Parses the host via `extract_url_host` rather than a
/// substring `contains("://127.0.0.1")` check -- the substring form also matched a host like
/// `127.0.0.10`, silently corrupting an already-reachable non-loopback server URL.
fn rewrite_server_endpoint(server_url: &str, target_address: &str) -> String {
    if target_address == "127.0.0.1" || target_address == "localhost" {
        return server_url.to_string();
    }

    match extract_url_host(server_url) {
        Some(host) if host == "127.0.0.1" || host == "localhost" => {
            server_url.replacen(&format!("://{host}"), &format!("://{target_address}"), 1)
        }
        _ => server_url.to_string(),
    }
}

/// Extracts the host component from a `scheme://host[:port][/path]` URL string, or `None` if
/// `url` has no `://` separator. Used by `normalize_with_host` to recover the fetched
/// kubeconfig's ORIGINAL server host before `rewrite_server_endpoint` replaces it with the
/// profile's SSH-reachable address, so `tls-server-name` can be set to a value the upstream
/// cluster's certificate is actually guaranteed to cover (the kubeconfig worked against that
/// host on the node itself). Also used by k8s_endpoints::curl_k8s_api to keep its TLS
/// verification consistent with kubectl's.
pub(crate) fn extract_url_host(url: &str) -> Option<String> {
    let after_scheme = url.split_once("://")?.1;
    let host_and_rest = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or(after_scheme);
    // IPv6 literals are bracketed (`[::1]:6443`); not expected from a real kubeconfig server
    // URL, but handled rather than mis-parsed into a colon-split fragment.
    if let Some(inside_brackets) = host_and_rest.strip_prefix('[') {
        return inside_brackets.split(']').next().map(|s| s.to_string());
    }
    Some(
        host_and_rest
            .rsplit_once(':')
            .map_or(host_and_rest, |(host, _port)| host)
            .to_string(),
    )
}

/// Port of a `scheme://host[:port][/path]` URL, defaulting to 443 (https) when absent. `None`
/// when the URL has no `://` or the port is not a valid u16.
pub(crate) fn extract_url_port(url: &str) -> Option<u16> {
    let after_scheme = url.split_once("://")?.1;
    let authority = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or(after_scheme);
    let port_part = match authority.strip_prefix('[') {
        Some(rest) => rest.split_once(']')?.1.strip_prefix(':'),
        None => authority.rsplit_once(':').map(|(_, port)| port),
    };
    match port_part {
        Some(p) => p.parse().ok(),
        None => Some(443),
    }
}

/// Replaces the authority (`host[:port]`) of `url`, keeping scheme, path, query and fragment.
fn replace_url_authority(url: &str, new_authority: &str) -> String {
    match url.split_once("://") {
        Some((scheme, rest)) => {
            let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
            format!("{scheme}://{new_authority}{}", &rest[end..])
        }
        None => url.to_string(),
    }
}

/// The API server host/port of a freshly fetched (single-cluster) kubeconfig, exactly as written
/// by the cluster -- i.e. relative to the control plane. This is the `-L` destination of the
/// bastion API tunnel (ADR-0009 D2).
pub(crate) fn original_api_target(raw_yaml: &str) -> Result<(String, u16), String> {
    let val: serde_yaml::Value =
        serde_yaml::from_str(raw_yaml).map_err(|e| format!("Invalid YAML format: {e}"))?;
    let server = val["clusters"][0]["cluster"]["server"]
        .as_str()
        .ok_or_else(|| "kubeconfig has no cluster server".to_string())?;
    let host =
        extract_url_host(server).ok_or_else(|| format!("unparseable server URL: {server}"))?;
    let port =
        extract_url_port(server).ok_or_else(|| format!("unparseable server port: {server}"))?;
    Ok((host, port))
}

/// True unless the (first) cluster's `insecure-skip-tls-verify` is absent or explicitly false.
/// An allow-list rather than matching "true": kubectl decodes kubeconfigs with YAML 1.1
/// semantics, where `yes`/`on`/`y` are also true but serde_yaml (YAML 1.2) yields a string, and
/// guessing wrong here hands credentials to a loopback impostor (ADR-0009 Security).
fn cluster_skips_tls_verify(val: &serde_yaml::Value) -> bool {
    match val["clusters"][0]["cluster"].get("insecure-skip-tls-verify") {
        None | Some(serde_yaml::Value::Null) => false,
        Some(serde_yaml::Value::Bool(b)) => *b,
        Some(serde_yaml::Value::String(s)) => !matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "false" | "no" | "off" | "n"
        ),
        Some(_) => true,
    }
}

const INSECURE_TUNNEL_REFUSAL: &str = "API tunnel refused: kubeconfig disables TLS verification (insecure-skip-tls-verify); a loopback endpoint could be impersonated by any local process";
const UNPINNED_TUNNEL_REFUSAL: &str = "API tunnel refused: kubeconfig has no inline cluster CA (certificate-authority-data); without a pinned CA any root in the macOS trust store could vouch for an impostor on the loopback port";
const UNREADABLE_TUNNEL_REFUSAL: &str =
    "API tunnel refused: kubeconfig TLS settings could not be read";

fn non_empty_str(v: Option<&serde_yaml::Value>) -> bool {
    v.and_then(|v| v.as_str())
        .is_some_and(|s| !s.trim().is_empty())
}

/// ADR-0009 Security: why this kubeconfig must not be pointed at a loopback tunnel, if at all.
/// TLS verification against a CA the kubeconfig itself pins is the only thing stopping another
/// local process (or user) that squats the port while the tunnel is down from receiving the
/// credentials. Skipped verification fails that outright; no CA would fall back to the system
/// trust store, where any installed root (e.g. an antivirus HTTPS-scanning root) could sign for
/// the original host. With a CA set, client-go trusts only that CA.
fn tunnel_tls_refusal(val: &serde_yaml::Value) -> Option<&'static str> {
    let cluster = &val["clusters"][0]["cluster"];
    if cluster_skips_tls_verify(val) {
        return Some(INSECURE_TUNNEL_REFUSAL);
    }
    // Only inline data counts: a `certificate-authority` path in a fetched kubeconfig names a
    // file on the remote node, and a local path could be one another local user can write.
    if !non_empty_str(cluster.get("certificate-authority-data")) {
        return Some(UNPINNED_TUNNEL_REFUSAL);
    }
    None
}

/// `tunnel_tls_refusal` for raw kubeconfig text; fails closed when it cannot be parsed.
pub(crate) fn tunnel_refusal_for_yaml(raw_yaml: &str) -> Option<&'static str> {
    match serde_yaml::from_str::<serde_yaml::Value>(raw_yaml) {
        Ok(val) => tunnel_tls_refusal(&val),
        Err(_) => Some(UNREADABLE_TUNNEL_REFUSAL),
    }
}

/// Points an already-written profile kubeconfig at a (possibly different) local tunnel port.
/// Used when the tunnel is re-established on a new port after an app restart. Returns whether
/// the file changed.
pub(crate) fn retarget_tunnel_port(
    path: &std::path::Path,
    local_port: u16,
) -> Result<bool, String> {
    let raw = std::fs::read_to_string(path).map_err(|e| e.to_string())?;
    let mut val: serde_yaml::Value = serde_yaml::from_str(&raw).map_err(|e| e.to_string())?;
    // ADR-0009 Security: never move credentials onto a loopback port without pinned TLS.
    if tunnel_tls_refusal(&val).is_some() {
        return Ok(false);
    }
    let Some(server) = val
        .get_mut("clusters")
        .and_then(|v| v.get_mut(0))
        .and_then(|v| v.get_mut("cluster"))
        .and_then(|v| v.get_mut("server"))
    else {
        return Ok(false);
    };
    let Some(current) = server.as_str() else {
        return Ok(false);
    };
    let updated = replace_url_authority(current, &format!("127.0.0.1:{local_port}"));
    if updated == current {
        return Ok(false);
    }
    *server = serde_yaml::Value::String(updated);
    let out = serde_yaml::to_string(&val).map_err(|e| e.to_string())?;
    write_kubeconfig_file_atomic(path, &out)?;
    Ok(true)
}

/// How the stored kubeconfig's `server` is made reachable from this Mac.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApiEndpoint {
    /// Rewrite a loopback server to the host's SSH address (pre-ADR-0009 behaviour).
    Direct,
    /// ADR-0009 D3: the app-managed SSH tunnel listens on `127.0.0.1:local_port`. The server is
    /// rewritten even when the original is a non-loopback address (the Mac cannot reach it).
    Tunnel { local_port: u16 },
}

pub fn normalize(raw_yaml: &str, profile_id: &str) -> Result<String, String> {
    normalize_with_host(raw_yaml, profile_id, None)
}

pub fn normalize_with_host(
    raw_yaml: &str,
    profile_id: &str,
    host: Option<&crate::services::config::Host>,
) -> Result<String, String> {
    normalize_with_endpoint(raw_yaml, profile_id, host, ApiEndpoint::Direct)
}

pub fn normalize_with_endpoint(
    raw_yaml: &str,
    profile_id: &str,
    host: Option<&crate::services::config::Host>,
    endpoint: ApiEndpoint,
) -> Result<String, String> {
    let mut val: serde_yaml::Value =
        serde_yaml::from_str(raw_yaml).map_err(|e| format!("Invalid YAML format: {e}"))?;

    let clusters_len = val
        .get("clusters")
        .and_then(|v| v.as_sequence())
        .map(|s| s.len());
    let contexts_len = val
        .get("contexts")
        .and_then(|v| v.as_sequence())
        .map(|s| s.len());
    let users_len = val
        .get("users")
        .and_then(|v| v.as_sequence())
        .map(|s| s.len());

    if clusters_len != Some(1) || contexts_len != Some(1) || users_len != Some(1) {
        return Err("multi-cluster kubeconfig is not supported in MVP".to_string());
    }
    // Defense in depth (ADR-0009 Security); callers already avoid this combination.
    if matches!(endpoint, ApiEndpoint::Tunnel { .. }) {
        if let Some(refusal) = tunnel_tls_refusal(&val) {
            return Err(refusal.to_string());
        }
    }

    let profile_val = serde_yaml::Value::String(profile_id.to_string());

    if let Some(cluster_item) = val.get_mut("clusters").and_then(|v| v.get_mut(0)) {
        if let Some(map) = cluster_item.as_mapping_mut() {
            map.insert(
                serde_yaml::Value::String("name".to_string()),
                profile_val.clone(),
            );

            // Normalize endpoint and add tls-server-name if host is provided (or tunnelled)
            if host.is_some() || matches!(endpoint, ApiEndpoint::Tunnel { .. }) {
                if let Some(inner) = map.get_mut("cluster").and_then(|v| v.as_mapping_mut()) {
                    let mut original_host: Option<String> = None;
                    if let Some(server_val) = inner.get_mut("server") {
                        if let Some(s) = server_val.as_str() {
                            let original = s.to_string();
                            let rewritten = match (endpoint, host) {
                                (ApiEndpoint::Tunnel { local_port }, _) => replace_url_authority(
                                    &original,
                                    &format!("127.0.0.1:{local_port}"),
                                ),
                                (ApiEndpoint::Direct, Some(h)) => {
                                    rewrite_server_endpoint(&original, &h.address)
                                }
                                (ApiEndpoint::Direct, None) => original.clone(),
                            };
                            // Only set tls-server-name when the server URL was actually
                            // rewritten to a different host: the fetched kubeconfig's TLS cert
                            // is guaranteed to cover the ORIGINAL host it worked against on the
                            // node (e.g. 127.0.0.1 for k3s), not the profile's host label,
                            // which is a user-chosen display name with no relation to the
                            // cluster's cert SANs. Go's x509 VerifyHostname matches IP SANs
                            // too, so an IP value here is fine.
                            if rewritten != original {
                                original_host = extract_url_host(&original);
                            }
                            *server_val = serde_yaml::Value::String(rewritten);
                        }
                    }

                    // Never override a tls-server-name already present in the fetched
                    // kubeconfig -- the cluster operator set it deliberately.
                    if !inner.contains_key("tls-server-name") {
                        if let Some(orig) = original_host {
                            inner.insert(
                                serde_yaml::Value::String("tls-server-name".to_string()),
                                serde_yaml::Value::String(orig),
                            );
                        }
                    }
                }
            }
        }
    }

    if let Some(ctx_item) = val.get_mut("contexts").and_then(|v| v.get_mut(0)) {
        if let Some(map) = ctx_item.as_mapping_mut() {
            map.insert(
                serde_yaml::Value::String("name".to_string()),
                profile_val.clone(),
            );
            if let Some(inner) = map.get_mut("context").and_then(|v| v.as_mapping_mut()) {
                inner.insert(
                    serde_yaml::Value::String("cluster".to_string()),
                    profile_val.clone(),
                );
                inner.insert(
                    serde_yaml::Value::String("user".to_string()),
                    profile_val.clone(),
                );
            }
        }
    }

    if let Some(user_item) = val.get_mut("users").and_then(|v| v.get_mut(0)) {
        if let Some(map) = user_item.as_mapping_mut() {
            map.insert(
                serde_yaml::Value::String("name".to_string()),
                profile_val.clone(),
            );
        }
    }

    if let Some(map) = val.as_mapping_mut() {
        map.insert(
            serde_yaml::Value::String("current-context".to_string()),
            profile_val,
        );
    }

    serde_yaml::to_string(&val).map_err(|e| format!("Failed to serialize normalized YAML: {e}"))
}

async fn fetch_remote_kubeconfig_content(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile: &Profile,
    host: &crate::services::config::Host,
    configured_path: &str,
    password: Option<&str>,
) -> Result<String, String> {
    use crate::services::config::AuthMode;

    // Defensive re-check at the sink: `store::upsert_profile` already validates `remote_path`
    // (a user-facing error) at the save boundary, but a profile loaded from disk is NOT
    // re-validated there (validate_profile deliberately skips remote_path so a legacy/unsafe
    // value never makes load_profiles drop an otherwise-valid profile -- see validate.rs). So
    // this is the only check standing between a persisted profile and the SSH argv
    // build_candidate_read_cmd interpolates it into. is_safe_remote_path treats "" (no
    // configured path) as safe; the candidate-building step right below skips it rather than
    // probing it.
    if !crate::services::validate::is_safe_remote_path(configured_path) {
        return Err(format!("invalid kubeconfig remote_path: {configured_path}"));
    }

    let alias = crate::services::ssh_config::ssh_alias(&profile.id, &host.name);
    let ssh_conf_path = paths.ssh_conf(&profile.id);

    // Read candidate paths over SSH so the local destination is never exposed to a
    // transfer-completion permission race. An empty configured_path means "unconfigured" and
    // is skipped here rather than probed as a literal candidate; the built-in list still runs.
    let mut candidates: Vec<&str> = Vec::new();
    if !configured_path.is_empty() {
        candidates.push(configured_path);
    }
    for p in CANDIDATE_KUBECONFIG_PATHS {
        if !candidates.contains(&p) {
            candidates.push(p);
        }
    }

    let pwd = match host.auth {
        AuthMode::Password => {
            // Refuse rather than risk it: the jump hop to the bastion (rendered into the -F
            // config without BatchMode) would drop into an interactive prompt if its own key
            // auth failed, and sshpass would answer that prompt with the TARGET's password --
            // leaking it to the bastion instead. Same reasoning as ssh::probe_password_auth.
            if profile.bastion.is_some() {
                return Err(
                    "password auth is not supported through a bastion/ProxyJump; use key auth for this host or remove the bastion"
                        .to_string(),
                );
            }
            Some(password.ok_or_else(|| "password required for password-auth host".to_string())?)
        }
        AuthMode::Key => None,
    };

    let mut last_ssh_err = String::new();
    let mut rejected_candidate = None;
    let tried_paths: Vec<&str> = candidates.clone();
    for candidate in candidates {
        let read_cmd = build_candidate_read_cmd(candidate);

        // Key mode keeps BatchMode=yes (never hang on a prompt). Password mode must omit it:
        // BatchMode disables the interactive password prompt that sshpass answers via SSHPASS
        // (same reasoning as ssh::probe_password_auth). StrictHostKeyChecking accept-new is
        // already baked into the generated -F config (ssh_config::render_profile_config), so it
        // doesn't need to be repeated here for either mode. Password mode also forces
        // password-only auth (ssh::push_password_auth_options) so a locked identity file never
        // hangs the prompt sshpass is waiting to answer.
        let (bin, ssh_args, env): (&str, Vec<String>, Vec<(String, String)>) = match pwd {
            None => (
                "ssh",
                vec![
                    "-F".to_string(),
                    ssh_conf_path.to_string_lossy().to_string(),
                    "-o".to_string(),
                    "BatchMode=yes".to_string(),
                    "-o".to_string(),
                    "ConnectTimeout=5".to_string(),
                    alias.clone(),
                    read_cmd,
                ],
                Vec::new(),
            ),
            Some(secret) => {
                let mut args = vec![
                    "-e".to_string(),
                    "ssh".to_string(),
                    "-F".to_string(),
                    ssh_conf_path.to_string_lossy().to_string(),
                    "-o".to_string(),
                    "ConnectTimeout=5".to_string(),
                ];
                crate::services::ssh::push_password_auth_options(&mut args);
                args.push(alias.clone());
                args.push(read_cmd);
                (
                    "sshpass",
                    args,
                    vec![("SSHPASS".to_string(), secret.to_string())],
                )
            }
        };

        let ssh_output = crate::services::ssh::run_with_host_key_retry_timed(
            runner,
            bin,
            &ssh_args,
            &env,
            host,
            profile.bastion.as_ref(),
        )
        .await;

        match ssh_output {
            Ok((out, auth_failed)) => {
                if out.success {
                    match validate_fetched_kubeconfig(&out.stdout) {
                        Ok(()) => return Ok(out.stdout),
                        Err(reason) => rejected_candidate = Some(format!("{candidate}: {reason}")),
                    }
                } else if !out.stderr.is_empty() {
                    last_ssh_err = out.stderr;
                    // Stop trying further candidate paths on an auth failure: each retry is
                    // another failed login against the same host, and repeating it across
                    // candidates risks tripping OpenSSH's PerSourcePenalties (or fail2ban-style
                    // tooling) and getting the client blocked entirely.
                    if auth_failed {
                        break;
                    }
                }
            }
            Err(e) => {
                last_ssh_err = e;
            }
        }
    }

    let rejection = rejected_candidate
        .map(|reason| format!("; rejected candidate: {reason}"))
        .unwrap_or_default();
    Err(format!(
        "kubeconfig fetch failed after trying {} candidate path(s) ({}); last error: {last_ssh_err}{rejection}. Check remote_path and remote read permissions (passwordless sudo or a user-readable kubeconfig)",
        tried_paths.len(),
        tried_paths.join(", ")
    ))
}

/// Builds the remote read command for one candidate kubeconfig path.
///
/// `sudo -n` (non-interactive) is tried first so a locked-down remote user can still read a
/// root-owned file without ever blocking on a password prompt; `-n` makes sudo fail immediately
/// instead of waiting when no password-less rule is configured, so the `||` falls through to a
/// plain `cat` for paths the connecting user already owns.
///
/// A candidate starting with `~/` is expanded via the remote shell's `$HOME` (double-quoted,
/// since OpenSSH runs this command through a login shell that would otherwise treat a
/// single-quoted `~` literally instead of expanding it -- Issue #31). The remainder of the path
/// after `~/` stays single-quoted exactly as every other candidate already is; this only changes
/// how the leading `~/` is rendered; it does not add or remove any quoting/escaping of
/// caller-provided path content.
fn build_candidate_read_cmd(candidate: &str) -> String {
    let quoted_path = match candidate.strip_prefix("~/") {
        Some(rest) => format!("\"$HOME\"/'{rest}'"),
        None => format!("'{candidate}'"),
    };
    format!("sudo -n cat {quoted_path} 2>/dev/null || cat {quoted_path}")
}

fn write_profile_kubeconfig(
    paths: &ClusterDeckPaths,
    profile_id: &str,
    normalized_yaml: &str,
) -> Result<std::path::PathBuf, String> {
    paths
        .ensure_dirs()
        .map_err(|e| format!("failed to create kubeconfigs directory: {e}"))?;
    let dest_path = paths.kubeconfig_file(profile_id);

    #[cfg(unix)]
    {
        use std::fs::OpenOptions;
        use std::io::Write;
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&dest_path)
            .map_err(|e| format!("failed to create kubeconfig file: {e}"))?;
        file.write_all(normalized_yaml.as_bytes())
            .map_err(|e| format!("failed to write kubeconfig file: {e}"))?;
    }
    #[cfg(not(unix))]
    {
        std::fs::write(&dest_path, normalized_yaml)
            .map_err(|e| format!("failed to write kubeconfig file: {e}"))?;
    }
    Ok(dest_path)
}

pub async fn fetch_and_store(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile: &Profile,
    password: Option<&str>,
) -> Result<KubeconfigSummary, String> {
    if !crate::services::validate::is_safe_profile_id(&profile.id) {
        return Err("invalid profile id".to_string());
    }

    let kube_source = profile
        .kubeconfig
        .as_ref()
        .ok_or_else(|| "Profile has no kubeconfig configuration".to_string())?;

    let host = profile
        .hosts
        .iter()
        .find(|h| h.name == kube_source.control_plane)
        .ok_or_else(|| {
            format!(
                "Control plane host '{}' not found in profile hosts",
                kube_source.control_plane
            )
        })?;

    // Bastion, if configured, remains key-auth only for the ProxyJump hop (its own SSH config
    // block always uses its IdentityFile); password auth here applies only to the target host.
    let raw_yaml = fetch_remote_kubeconfig_content(
        runner,
        paths,
        profile,
        host,
        &kube_source.remote_path,
        password,
    )
    .await?;

    // ADR-0009 D1: only bastion profiles get an app-managed API tunnel; direct profiles keep
    // the endpoint rewrite untouched. A tunnel failure is non-fatal (D5b): fall back to the
    // direct endpoint, exactly the pre-tunnel behaviour, and report why.
    let mut tunnel_error = None;
    let mut endpoint = ApiEndpoint::Direct;
    // Security (ADR-0009): only a kubeconfig with verified, CA-pinned TLS is tunnelled (see
    // tunnel_tls_refusal). Fails closed on unparseable YAML, which normalize rejects below
    // anyway -- a tunnel spawned first would be left without a kubeconfig using it.
    let refusal = tunnel_refusal_for_yaml(&raw_yaml);
    if let (Some(reason), true) = (refusal, profile.bastion.is_some()) {
        tunnel_error = Some(reason.to_string());
    } else if profile.bastion.is_some() {
        let ensured = match original_api_target(&raw_yaml) {
            Ok((orig_host, orig_port)) => {
                crate::services::tunnel::global()
                    .ensure_tunnel(runner, paths, profile, &orig_host, orig_port)
                    .await
            }
            Err(e) => Err(e),
        };
        match ensured {
            Ok(local_port) => endpoint = ApiEndpoint::Tunnel { local_port },
            Err(e) => tunnel_error = Some(format!("API tunnel failed: {e}")),
        }
    }

    let normalized = normalize_with_endpoint(&raw_yaml, &profile.id, Some(host), endpoint);
    // Whenever this fetch does not end with a kubeconfig pointing at the tunnel (refused, failed,
    // or normalize error), retire any tunnel and persisted target from an earlier fetch. This
    // runs only after the file is written: a concurrent Verify that already passed its pre-spawn
    // check either gets its tunnel killed here or sees the new file in its post-spawn re-check.
    let retire = profile.bastion.is_some()
        && (normalized.is_err() || !matches!(endpoint, ApiEndpoint::Tunnel { .. }));
    let written = match normalized {
        Ok(normalized_yaml) => write_profile_kubeconfig(paths, &profile.id, &normalized_yaml),
        Err(e) => Err(e),
    };
    if retire {
        crate::services::tunnel::global()
            .retire(paths, &profile.id)
            .await;
    }
    let dest_path = written?;

    Ok(KubeconfigSummary {
        cluster_name: profile.id.clone(),
        context_name: profile.id.clone(),
        local_path: dest_path.to_string_lossy().to_string(),
        tunnel_error,
    })
}

#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct BackupKubeconfigResult {
    pub backed_up: bool,
    pub backup_path: Option<String>,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct MergeKubeconfigResult {
    pub success: bool,
    pub target_path: String,
    pub context_name: String,
    pub clusters_count: usize,
    pub contexts_count: usize,
    pub backup: Option<BackupKubeconfigResult>,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct KubeconfigBackupInfo {
    pub filename: String,
    pub path: String,
    pub size_bytes: u64,
    pub modified_at: String,
}

#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct KubeContextInfo {
    pub name: String,
    pub cluster: String,
    pub user: String,
    pub server: String,
    pub is_current: bool,
}

#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct UserKubeconfigDetails {
    pub path: String,
    pub exists: bool,
    pub size_bytes: u64,
    pub current_context: Option<String>,
    pub contexts: Vec<KubeContextInfo>,
    pub raw_yaml: Option<String>,
}

#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct ManagedProfileKubeconfig {
    pub profile_id: String,
    pub profile_name: String,
    pub path: String,
    pub exists: bool,
    pub size_bytes: u64,
    pub current_context: Option<String>,
    pub server: Option<String>,
}

pub fn resolve_user_kubeconfig_path() -> Result<std::path::PathBuf, String> {
    let home =
        std::env::var("HOME").map_err(|_| "HOME environment variable is not set".to_string())?;
    Ok(std::path::PathBuf::from(home).join(".kube").join("config"))
}

pub fn resolve_user_kube_bak_dir() -> Result<std::path::PathBuf, String> {
    let home =
        std::env::var("HOME").map_err(|_| "HOME environment variable is not set".to_string())?;
    Ok(std::path::PathBuf::from(home).join(".kube").join("bak"))
}

pub fn backup_user_kubeconfig(move_file: bool) -> Result<BackupKubeconfigResult, String> {
    let src_path = resolve_user_kubeconfig_path()?;
    let bak_dir = resolve_user_kube_bak_dir()?;
    backup_kubeconfig_file(&src_path, &bak_dir, move_file)
}

pub fn backup_kubeconfig_file(
    src_path: &std::path::Path,
    bak_dir: &std::path::Path,
    move_file: bool,
) -> Result<BackupKubeconfigResult, String> {
    if !src_path.exists() {
        return Ok(BackupKubeconfigResult {
            backed_up: false,
            backup_path: None,
            message: format!("No kubeconfig found at {}", src_path.display()),
        });
    }

    std::fs::create_dir_all(bak_dir)
        .map_err(|e| format!("Failed to create backup directory: {e}"))?;

    let timestamp = chrono::Local::now().format("%Y%m%d_%H%M%S").to_string();
    let bak_filename = format!("config.{}", timestamp);
    let mut dest_path = bak_dir.join(&bak_filename);

    if dest_path.exists() {
        let nanos = chrono::Local::now().timestamp_subsec_nanos();
        dest_path = bak_dir.join(format!("config.{timestamp}_{nanos}"));
    }

    if move_file {
        if std::fs::rename(src_path, &dest_path).is_err() {
            std::fs::copy(src_path, &dest_path)
                .map_err(|e| format!("Failed to copy file to backup: {e}"))?;
            std::fs::remove_file(src_path)
                .map_err(|e| format!("Failed to remove original file during move: {e}"))?;
        }
    } else {
        std::fs::copy(src_path, &dest_path)
            .map_err(|e| format!("Failed to copy file to backup: {e}"))?;
    }

    #[cfg(unix)]
    {
        use std::fs::Permissions;
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&dest_path, Permissions::from_mode(0o600));
    }

    let action = if move_file { "Moved" } else { "Copied" };
    Ok(BackupKubeconfigResult {
        backed_up: true,
        backup_path: Some(dest_path.to_string_lossy().to_string()),
        message: format!("{action} {} to {}", src_path.display(), dest_path.display()),
    })
}

pub fn write_kubeconfig_file_atomic(path: &std::path::Path, content: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Failed to create directory: {e}"))?;
    }

    let parent_dir = path.parent().unwrap_or_else(|| std::path::Path::new("."));
    let tmp_filename = format!(
        ".kubeconfig-tmp-{}-{}",
        std::process::id(),
        chrono::Local::now().timestamp_subsec_nanos()
    );
    let tmp_path = parent_dir.join(tmp_filename);

    #[cfg(unix)]
    {
        use std::fs::OpenOptions;
        use std::io::Write;
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp_path)
            .map_err(|e| format!("Failed to create temp kubeconfig: {e}"))?;
        file.write_all(content.as_bytes())
            .map_err(|e| format!("Failed to write temp kubeconfig: {e}"))?;
    }
    #[cfg(not(unix))]
    {
        std::fs::write(&tmp_path, content)
            .map_err(|e| format!("Failed to write temp kubeconfig: {e}"))?;
    }

    std::fs::rename(&tmp_path, path).map_err(|e| {
        let _ = std::fs::remove_file(&tmp_path);
        format!("Failed to atomically replace kubeconfig file: {e}")
    })?;

    Ok(())
}

pub fn is_safe_filename(name: &str) -> bool {
    if name.is_empty() || name.len() > 255 {
        return false;
    }
    if name.contains('/') || name.contains('\\') || name.contains("..") {
        return false;
    }
    name.chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '_' || c == '-')
}

pub fn list_kubeconfig_backups() -> Result<Vec<KubeconfigBackupInfo>, String> {
    let bak_dir = resolve_user_kube_bak_dir()?;
    if !bak_dir.exists() {
        return Ok(Vec::new());
    }

    let entries =
        std::fs::read_dir(&bak_dir).map_err(|e| format!("Failed to read backup directory: {e}"))?;

    let mut backups = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file() {
            let filename = entry.file_name().to_string_lossy().to_string();
            if filename.starts_with("config") {
                let metadata = entry.metadata().ok();
                let size_bytes = metadata.as_ref().map(|m| m.len()).unwrap_or(0);
                let modified_at = metadata
                    .and_then(|m| m.modified().ok())
                    .map(|st| {
                        let dt: chrono::DateTime<chrono::Local> = st.into();
                        dt.format("%Y-%m-%d %H:%M:%S").to_string()
                    })
                    .unwrap_or_else(|| "Unknown".to_string());

                backups.push(KubeconfigBackupInfo {
                    filename,
                    path: path.to_string_lossy().to_string(),
                    size_bytes,
                    modified_at,
                });
            }
        }
    }

    backups.sort_by(|a, b| b.filename.cmp(&a.filename));
    Ok(backups)
}

pub fn restore_kubeconfig_backup(filename: &str) -> Result<BackupKubeconfigResult, String> {
    if !is_safe_filename(filename) {
        return Err("Invalid backup filename".to_string());
    }

    let bak_dir = resolve_user_kube_bak_dir()?;
    let backup_file = bak_dir.join(filename);
    if !backup_file.exists() {
        return Err(format!("Backup file '{filename}' does not exist"));
    }

    let content = std::fs::read_to_string(&backup_file)
        .map_err(|e| format!("Failed to read backup file: {e}"))?;
    if !is_valid_kubeconfig_yaml(&content) {
        return Err("Backup file is not valid kubeconfig YAML".to_string());
    }

    let user_config_path = resolve_user_kubeconfig_path()?;
    if user_config_path.exists() {
        let _ = backup_kubeconfig_file(&user_config_path, &bak_dir, false);
    }

    write_kubeconfig_file_atomic(&user_config_path, &content)?;

    Ok(BackupKubeconfigResult {
        backed_up: true,
        backup_path: Some(backup_file.to_string_lossy().to_string()),
        message: format!("Restored ~/.kube/config from {filename}"),
    })
}

pub fn delete_kubeconfig_backup(filename: &str) -> Result<(), String> {
    if !is_safe_filename(filename) {
        return Err("Invalid backup filename".to_string());
    }

    let bak_dir = resolve_user_kube_bak_dir()?;
    let backup_file = bak_dir.join(filename);
    if !backup_file.exists() {
        return Err(format!("Backup file '{filename}' does not exist"));
    }

    std::fs::remove_file(&backup_file).map_err(|e| format!("Failed to delete backup file: {e}"))?;
    Ok(())
}

pub fn get_user_kubeconfig_details(include_raw: bool) -> Result<UserKubeconfigDetails, String> {
    let user_config_path = resolve_user_kubeconfig_path()?;
    if !user_config_path.exists() {
        return Ok(UserKubeconfigDetails {
            path: user_config_path.to_string_lossy().to_string(),
            exists: false,
            size_bytes: 0,
            current_context: None,
            contexts: Vec::new(),
            raw_yaml: None,
        });
    }

    let content = std::fs::read_to_string(&user_config_path)
        .map_err(|e| format!("Failed to read ~/.kube/config: {e}"))?;
    let metadata = std::fs::metadata(&user_config_path).ok();
    let size_bytes = metadata.map(|m| m.len()).unwrap_or(0);

    let val: serde_yaml::Value =
        serde_yaml::from_str(&content).map_err(|e| format!("Failed to parse YAML: {e}"))?;

    let current_context = val
        .get("current-context")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    let mut contexts = Vec::new();
    if let Some(ctx_seq) = val.get("contexts").and_then(|v| v.as_sequence()) {
        let clusters_seq = val.get("clusters").and_then(|v| v.as_sequence());
        for item in ctx_seq {
            let name = item
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if name.is_empty() {
                continue;
            }
            let inner = item.get("context");
            let cluster = inner
                .and_then(|i| i.get("cluster"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let user = inner
                .and_then(|i| i.get("user"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();

            let server = clusters_seq
                .and_then(|seq| {
                    seq.iter()
                        .find(|c| c.get("name").and_then(|v| v.as_str()) == Some(cluster.as_str()))
                })
                .and_then(|c| c.get("cluster"))
                .and_then(|c| c.get("server"))
                .and_then(|s| s.as_str())
                .unwrap_or("—")
                .to_string();

            let is_current = current_context.as_deref() == Some(name.as_str());

            contexts.push(KubeContextInfo {
                name,
                cluster,
                user,
                server,
                is_current,
            });
        }
    }

    Ok(UserKubeconfigDetails {
        path: user_config_path.to_string_lossy().to_string(),
        exists: true,
        size_bytes,
        current_context,
        contexts,
        raw_yaml: if include_raw { Some(content) } else { None },
    })
}

pub fn set_current_context(context_name: &str) -> Result<(), String> {
    let user_config_path = resolve_user_kubeconfig_path()?;
    if !user_config_path.exists() {
        return Err("~/.kube/config does not exist".to_string());
    }

    let content = std::fs::read_to_string(&user_config_path)
        .map_err(|e| format!("Failed to read ~/.kube/config: {e}"))?;
    let mut val: serde_yaml::Value =
        serde_yaml::from_str(&content).map_err(|e| format!("Failed to parse YAML: {e}"))?;

    let exists = val
        .get("contexts")
        .and_then(|v| v.as_sequence())
        .map(|seq| {
            seq.iter()
                .any(|c| c.get("name").and_then(|n| n.as_str()) == Some(context_name))
        })
        .unwrap_or(false);

    if !exists {
        return Err(format!(
            "Context '{context_name}' not found in ~/.kube/config"
        ));
    }

    if let Some(map) = val.as_mapping_mut() {
        map.insert(
            serde_yaml::Value::String("current-context".to_string()),
            serde_yaml::Value::String(context_name.to_string()),
        );
    }

    let serialized =
        serde_yaml::to_string(&val).map_err(|e| format!("Failed to serialize YAML: {e}"))?;
    write_kubeconfig_file_atomic(&user_config_path, &serialized)?;
    Ok(())
}

pub fn delete_user_kube_context(context_name: &str) -> Result<(), String> {
    let user_config_path = resolve_user_kubeconfig_path()?;
    if !user_config_path.exists() {
        return Err("~/.kube/config does not exist".to_string());
    }

    let content = std::fs::read_to_string(&user_config_path)
        .map_err(|e| format!("Failed to read ~/.kube/config: {e}"))?;
    let mut val: serde_yaml::Value =
        serde_yaml::from_str(&content).map_err(|e| format!("Failed to parse YAML: {e}"))?;

    let bak_dir = resolve_user_kube_bak_dir()?;
    let _ = backup_kubeconfig_file(&user_config_path, &bak_dir, false);

    let mut context_found = false;
    if let Some(ctx_seq) = val.get_mut("contexts").and_then(|v| v.as_sequence_mut()) {
        if let Some(pos) = ctx_seq
            .iter()
            .position(|c| c.get("name").and_then(|n| n.as_str()) == Some(context_name))
        {
            ctx_seq.remove(pos);
            context_found = true;
        }
    }

    if !context_found {
        return Err(format!("Context '{context_name}' not found"));
    }

    let is_current = val
        .get("current-context")
        .and_then(|v| v.as_str())
        .map(|s| s == context_name)
        .unwrap_or(false);

    if is_current {
        let next_ctx = val
            .get("contexts")
            .and_then(|v| v.as_sequence())
            .and_then(|s| s.first())
            .and_then(|c| c.get("name"))
            .and_then(|n| n.as_str())
            .unwrap_or("")
            .to_string();

        if let Some(map) = val.as_mapping_mut() {
            if next_ctx.is_empty() {
                map.remove(serde_yaml::Value::String("current-context".to_string()));
            } else {
                map.insert(
                    serde_yaml::Value::String("current-context".to_string()),
                    serde_yaml::Value::String(next_ctx),
                );
            }
        }
    }

    let serialized =
        serde_yaml::to_string(&val).map_err(|e| format!("Failed to serialize YAML: {e}"))?;
    write_kubeconfig_file_atomic(&user_config_path, &serialized)?;
    Ok(())
}

pub fn list_managed_profile_kubeconfigs(
    paths: &ClusterDeckPaths,
) -> Result<Vec<ManagedProfileKubeconfig>, String> {
    let profiles = crate::services::store::load_profiles(paths)?;
    let mut list = Vec::new();

    for p in profiles {
        let file_path = paths.kubeconfig_file(&p.id);
        let exists = file_path.exists();
        let mut size_bytes = 0;
        let mut current_context = None;
        let mut server = None;

        if exists {
            if let Ok(metadata) = std::fs::metadata(&file_path) {
                size_bytes = metadata.len();
            }
            if let Ok(content) = std::fs::read_to_string(&file_path) {
                if let Ok(val) = serde_yaml::from_str::<serde_yaml::Value>(&content) {
                    current_context = val
                        .get("current-context")
                        .and_then(|v| v.as_str())
                        .map(str::to_string);
                    server = val
                        .get("clusters")
                        .and_then(|v| v.as_sequence())
                        .and_then(|s| s.first())
                        .and_then(|c| c.get("cluster"))
                        .and_then(|c| c.get("server"))
                        .and_then(|s| s.as_str())
                        .map(str::to_string);
                }
            }
        }

        list.push(ManagedProfileKubeconfig {
            profile_id: p.id,
            profile_name: p.name,
            path: file_path.to_string_lossy().to_string(),
            exists,
            size_bytes,
            current_context,
            server,
        });
    }

    Ok(list)
}

pub async fn open_path_in_finder(runner: &dyn CommandRunner, path_str: &str) -> Result<(), String> {
    let p = std::path::Path::new(path_str);
    if !p.exists() {
        return Err(format!("Path does not exist: {path_str}"));
    }
    let target = if p.is_file() {
        vec!["-R".to_string(), path_str.to_string()]
    } else {
        vec![path_str.to_string()]
    };

    crate::services::process::open_with_system(runner, &target, "").await
}

pub fn merge_yaml_kubeconfigs(
    base_yaml: &str,
    overlay_yaml: &str,
    current_context: Option<&str>,
) -> Result<String, String> {
    let mut base_val: serde_yaml::Value =
        serde_yaml::from_str(base_yaml).map_err(|e| format!("Invalid base YAML: {e}"))?;
    let overlay_val: serde_yaml::Value =
        serde_yaml::from_str(overlay_yaml).map_err(|e| format!("Invalid overlay YAML: {e}"))?;

    // An empty/whitespace/comments-only base file parses as `Value::Null` rather than an empty
    // mapping; treat that as "start from nothing" instead of silently no-op'ing every insert
    // below via `as_mapping_mut() == None`. Any other non-mapping top-level (a sequence, a
    // scalar, ...) is not a kubeconfig shape we can merge into, so fail before writing anything
    // rather than reporting success while dropping the overlay entries.
    if base_val.is_null() {
        base_val = serde_yaml::Value::Mapping(serde_yaml::Mapping::new());
    } else if !base_val.is_mapping() {
        return Err("Existing kubeconfig is not a YAML mapping; refusing to merge".to_string());
    }

    for list_key in &["clusters", "contexts", "users"] {
        let key_val = serde_yaml::Value::String((*list_key).to_string());
        if let Some(overlay_list) = overlay_val.get(&key_val).and_then(|v| v.as_sequence()) {
            if base_val
                .get(&key_val)
                .and_then(|v| v.as_sequence())
                .is_none()
            {
                if let Some(map) = base_val.as_mapping_mut() {
                    map.insert(key_val.clone(), serde_yaml::Value::Sequence(Vec::new()));
                }
            }

            if let Some(base_list) = base_val.get_mut(&key_val).and_then(|v| v.as_sequence_mut()) {
                for item in overlay_list {
                    let item_name = item.get("name").and_then(|n| n.as_str());
                    if let Some(name) = item_name {
                        if let Some(idx) = base_list
                            .iter()
                            .position(|b| b.get("name").and_then(|n| n.as_str()) == Some(name))
                        {
                            base_list[idx] = item.clone();
                        } else {
                            base_list.push(item.clone());
                        }
                    } else {
                        base_list.push(item.clone());
                    }
                }
            }
        }
    }

    if let Some(ctx) = current_context {
        if let Some(map) = base_val.as_mapping_mut() {
            map.insert(
                serde_yaml::Value::String("current-context".to_string()),
                serde_yaml::Value::String(ctx.to_string()),
            );
        }
    }

    serde_yaml::to_string(&base_val).map_err(|e| format!("Failed to serialize merged YAML: {e}"))
}

/// Shape of the placeholder kubeconfig generate_default_kubeconfig emits when a profile has no
/// fetched kubeconfig yet. Field order matches the document's key order. Deliberately carries no
/// `tls-server-name`: unlike normalize_with_host (which derives it from a real fetched
/// kubeconfig's ORIGINAL server host -- a value its cert is guaranteed to cover), this function
/// synthesizes a server URL from scratch with no fetched kubeconfig to draw an original host
/// from, so there is no known-good value to put there. `insecure-skip-tls-verify: true` is set
/// unconditionally here anyway, so the field would be inert for this placeholder's own
/// connection; it was previously the profile's host label, which has no relation to any cert.
#[derive(Serialize)]
struct DefaultKubeconfigDoc {
    #[serde(rename = "apiVersion")]
    api_version: String,
    kind: String,
    clusters: Vec<DefaultClusterItem>,
    contexts: Vec<DefaultContextItem>,
    #[serde(rename = "current-context")]
    current_context: String,
    users: Vec<DefaultUserItem>,
}

#[derive(Serialize)]
struct DefaultClusterItem {
    name: String,
    cluster: DefaultClusterSpec,
}

#[derive(Serialize)]
struct DefaultClusterSpec {
    server: String,
    #[serde(rename = "insecure-skip-tls-verify")]
    insecure_skip_tls_verify: bool,
}

#[derive(Serialize)]
struct DefaultContextItem {
    name: String,
    context: DefaultContextSpec,
}

#[derive(Serialize)]
struct DefaultContextSpec {
    cluster: String,
    user: String,
}

#[derive(Serialize)]
struct DefaultUserItem {
    name: String,
    user: serde_yaml::Mapping,
}

pub fn generate_default_kubeconfig(profile: &Profile) -> Result<String, String> {
    if !crate::services::validate::is_safe_profile_id(&profile.id) {
        return Err("invalid profile id".to_string());
    }

    let host_addr = if let Some(ref kc) = profile.kubeconfig {
        if let Some(h) = profile.hosts.iter().find(|h| h.name == kc.control_plane) {
            h.address.as_str()
        } else if let Some(first) = profile.hosts.first() {
            first.address.as_str()
        } else {
            "127.0.0.1"
        }
    } else if let Some(first) = profile.hosts.first() {
        first.address.as_str()
    } else {
        "127.0.0.1"
    };

    let server_url = format!("https://{host_addr}:6443");
    let profile_id = profile.id.clone();

    let doc = DefaultKubeconfigDoc {
        api_version: "v1".to_string(),
        kind: "Config".to_string(),
        clusters: vec![DefaultClusterItem {
            name: profile_id.clone(),
            cluster: DefaultClusterSpec {
                server: server_url,
                insecure_skip_tls_verify: true,
            },
        }],
        contexts: vec![DefaultContextItem {
            name: profile_id.clone(),
            context: DefaultContextSpec {
                cluster: profile_id.clone(),
                user: profile_id.clone(),
            },
        }],
        current_context: profile_id.clone(),
        users: vec![DefaultUserItem {
            name: profile_id,
            user: serde_yaml::Mapping::new(),
        }],
    };

    serde_yaml::to_string(&doc)
        .map_err(|e| format!("Failed to serialize generated kubeconfig: {e}"))
}

pub async fn ensure_profile_kubeconfig(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile: &Profile,
) -> Result<std::path::PathBuf, String> {
    if !crate::services::validate::is_safe_profile_id(&profile.id) {
        return Err("invalid profile id".to_string());
    }

    let dest_path = paths.kubeconfig_file(&profile.id);
    if dest_path.exists() {
        return Ok(dest_path);
    }

    // No password here: this is a fallback "ensure something exists locally" helper invoked
    // outside the Connect/Test/fetch flows (e.g. before merging into ~/.kube/config), where the
    // ephemeral password from the UI is out of scope. Password-auth control planes fall through
    // to the generated-default kubeconfig below, same as any other fetch failure.
    if profile.kubeconfig.is_some()
        && fetch_and_store(runner, paths, profile, None).await.is_ok()
        && dest_path.exists()
    {
        return Ok(dest_path);
    }

    let generated = generate_default_kubeconfig(profile)?;
    paths
        .ensure_dirs()
        .map_err(|e| format!("Failed to create kubeconfigs directory: {e}"))?;
    write_kubeconfig_file_atomic(&dest_path, &generated)?;

    Ok(dest_path)
}

/// Whether a merge into the user's kubeconfig switches its `current-context` to the profile.
/// User-initiated merges select it; background syncs (startup restore, verify) must not change
/// what the user has selected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CurrentContext {
    Select,
    Preserve,
}

/// Serializes in-app read-modify-write of the user kubeconfig so concurrent profile merges
/// cannot lose each other's writes. External writers are not detected.
static USER_CONFIG_WRITE: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

pub async fn merge_profile_kubeconfig_to_user_config(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    profile: &Profile,
    backup_first: bool,
    context: CurrentContext,
) -> Result<MergeKubeconfigResult, String> {
    ensure_profile_kubeconfig(runner, paths, profile).await?;
    let user_config_path = resolve_user_kubeconfig_path()?;
    let bak_dir = resolve_user_kube_bak_dir()?;
    merge_profile_kubeconfig_to_file(
        paths,
        &profile.id,
        &user_config_path,
        Some(&bak_dir),
        backup_first,
        context,
    )
    .await
}

pub fn is_profile_present_in_user_config(profile_id: &str) -> bool {
    let Ok(path) = resolve_user_kubeconfig_path() else {
        return false;
    };
    if !path.exists() {
        return false;
    }
    let Ok(content) = std::fs::read_to_string(&path) else {
        return false;
    };
    let Ok(val) = serde_yaml::from_str::<serde_yaml::Value>(&content) else {
        return false;
    };

    for key in &["clusters", "contexts", "users"] {
        if let Some(items) = val.get(*key).and_then(|v| v.as_sequence()) {
            if items
                .iter()
                .any(|item| item.get("name").and_then(|n| n.as_str()) == Some(profile_id))
            {
                return true;
            }
        }
    }
    false
}

/// True when `user_config_path` already holds the profile's cluster entry (matched by name, as
/// `merge_yaml_kubeconfigs` upserts) but with a different `server` than the stored per-profile
/// kubeconfig. Issue #116: a retarget whose merge failed (or never ran) leaves exactly this
/// state, and the next start picks the same port so the retarget itself reports "no change".
/// Absent file/entry is `Ok(false)` (nothing ClusterDeck owns to repair); a read or parse
/// failure is `Err` (path and OS/parse reason only, never file content).
pub fn user_config_server_is_stale(
    user_config_path: &std::path::Path,
    profile_kubeconfig_path: &std::path::Path,
) -> Result<bool, String> {
    fn load(path: &std::path::Path) -> Result<Option<serde_yaml::Value>, String> {
        let raw = match std::fs::read_to_string(path) {
            Ok(r) => r,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("cannot read {}: {e}", path.display())),
        };
        serde_yaml::from_str(&raw)
            .map(Some)
            .map_err(|e| format!("cannot parse {}: {e}", path.display()))
    }
    let Some(profile_val) = load(profile_kubeconfig_path)? else {
        return Ok(false);
    };
    let Some(profile_cluster) = profile_val["clusters"]
        .as_sequence()
        .and_then(|s| s.first())
    else {
        return Ok(false);
    };
    let (Some(name), Some(want)) = (
        profile_cluster["name"].as_str(),
        profile_cluster["cluster"]["server"].as_str(),
    ) else {
        return Ok(false);
    };
    let Some(user_val) = load(user_config_path)? else {
        return Ok(false);
    };
    Ok(user_val["clusters"]
        .as_sequence()
        .and_then(|items| items.iter().find(|c| c["name"].as_str() == Some(name)))
        .and_then(|c| c["cluster"]["server"].as_str())
        .is_some_and(|have| have != want))
}

pub async fn merge_profile_kubeconfig_to_file(
    paths: &ClusterDeckPaths,
    profile_id: &str,
    user_config_path: &std::path::Path,
    bak_dir: Option<&std::path::Path>,
    backup_first: bool,
    context: CurrentContext,
) -> Result<MergeKubeconfigResult, String> {
    if !crate::services::validate::is_safe_profile_id(profile_id) {
        return Err("invalid profile id".to_string());
    }

    let profile_kc_path = paths.kubeconfig_file(profile_id);
    if !profile_kc_path.exists() {
        return Err(format!(
            "Profile kubeconfig for '{profile_id}' not found. Run 'Connect / Sync' first."
        ));
    }

    let profile_raw = std::fs::read_to_string(&profile_kc_path)
        .map_err(|e| format!("Failed to read profile kubeconfig: {e}"))?;
    if !is_valid_kubeconfig_yaml(&profile_raw) {
        return Err("Profile kubeconfig is not valid YAML".to_string());
    }
    validate_fetched_kubeconfig(&profile_raw).map_err(|reason| {
        format!("Profile kubeconfig is not ready to merge: {reason}. Run Connect / Sync first")
    })?;

    let _write_guard = USER_CONFIG_WRITE.lock().await;
    let mut backup_result = None;
    if backup_first && user_config_path.exists() {
        if let Some(bak_d) = bak_dir {
            match backup_kubeconfig_file(user_config_path, bak_d, false) {
                Ok(res) => backup_result = Some(res),
                Err(e) => return Err(format!("Safety backup before merge failed: {e}")),
            }
        }
    }

    if !user_config_path.exists() {
        write_kubeconfig_file_atomic(user_config_path, &profile_raw)?;
        return Ok(MergeKubeconfigResult {
            success: true,
            target_path: user_config_path.to_string_lossy().to_string(),
            context_name: profile_id.to_string(),
            clusters_count: 1,
            contexts_count: 1,
            backup: backup_result,
            message: format!(
                "Created {} with profile context '{profile_id}'",
                user_config_path.display()
            ),
        });
    }

    // Deterministic name-based upsert (merge_yaml_kubeconfigs), not `kubectl config view
    // --flatten`: kubectl's flatten merge keeps the FIRST occurrence of a duplicate
    // cluster/context/user name, so a stale entry already in the user's kubeconfig would win
    // over the freshly fetched profile entry (issue #27). merge_yaml_kubeconfigs replaces
    // matching-name entries with the overlay's (profile's) version while preserving unrelated
    // entries, and it fails on unparseable YAML *before* any write, so a corrupt existing file
    // is reported instead of being clobbered.
    let existing_raw = std::fs::read_to_string(user_config_path)
        .map_err(|e| format!("Failed to read existing kubeconfig: {e}"))?;
    let final_yaml = merge_yaml_kubeconfigs(
        &existing_raw,
        &profile_raw,
        (context == CurrentContext::Select).then_some(profile_id),
    )?;

    write_kubeconfig_file_atomic(user_config_path, &final_yaml)?;

    let mut clusters_count = 0;
    let mut contexts_count = 0;
    if let Ok(val) = serde_yaml::from_str::<serde_yaml::Value>(&final_yaml) {
        clusters_count = val
            .get("clusters")
            .and_then(|v| v.as_sequence())
            .map(|s| s.len())
            .unwrap_or(0);
        contexts_count = val
            .get("contexts")
            .and_then(|v| v.as_sequence())
            .map(|s| s.len())
            .unwrap_or(0);
    }

    Ok(MergeKubeconfigResult {
        success: true,
        target_path: user_config_path.to_string_lossy().to_string(),
        context_name: profile_id.to_string(),
        clusters_count,
        contexts_count,
        backup: backup_result,
        message: format!(
            "Merged context '{profile_id}' into {} (Total: {clusters_count} clusters, {contexts_count} contexts)",
            user_config_path.display()
        ),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::config::{AuthMode, BootstrapPolicy, Host, KubeconfigSource};
    use crate::services::process::CommandOutput;
    use async_trait::async_trait;
    use std::sync::atomic::{AtomicBool, Ordering};

    struct FakeSshRunner {
        sample_yaml: String,
        ssh_called: AtomicBool,
    }

    #[async_trait]
    impl CommandRunner for FakeSshRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            if bin == "ssh" {
                self.ssh_called.store(true, Ordering::SeqCst);
                return Ok(CommandOutput {
                    stdout: self.sample_yaml.clone(),
                    stderr: String::new(),
                    success: true,
                });
            }
            Err(format!("unexpected command {bin}"))
        }
    }

    const SAMPLE: &str = r#"
apiVersion: v1
kind: Config
clusters:
  - name: original-cluster
    cluster:
      server: https://192.0.2.10:6443
      certificate-authority-data: ZmFrZS1jYQ==
contexts:
  - name: original-context
    context:
      cluster: original-cluster
      user: original-user
current-context: original-context
users:
  - name: original-user
    user:
      client-certificate-data: ZmFrZS1jZXJ0
      client-key-data: ZmFrZS1rZXk=
"#;

    #[test]
    fn normalize_renames_cluster_context_and_user_to_profile_id() {
        let normalized = normalize(SAMPLE, "cka").unwrap();
        let value: serde_yaml::Value = serde_yaml::from_str(&normalized).unwrap();
        assert_eq!(value["current-context"].as_str().unwrap(), "cka");
        assert_eq!(value["clusters"][0]["name"].as_str().unwrap(), "cka");
        assert_eq!(value["contexts"][0]["name"].as_str().unwrap(), "cka");
        assert_eq!(
            value["contexts"][0]["context"]["cluster"].as_str().unwrap(),
            "cka"
        );
        assert_eq!(
            value["contexts"][0]["context"]["user"].as_str().unwrap(),
            "cka"
        );
        assert_eq!(value["users"][0]["name"].as_str().unwrap(), "cka");
        // certificate data must survive untouched
        assert_eq!(
            value["clusters"][0]["cluster"]["certificate-authority-data"]
                .as_str()
                .unwrap(),
            "ZmFrZS1jYQ=="
        );
    }

    #[test]
    fn fetch_validation_rejects_placeholder_and_accepts_credentials() {
        let placeholder = SAMPLE.replace(
            "client-certificate-data: ZmFrZS1jZXJ0\n      client-key-data: ZmFrZS1rZXk=",
            "{}",
        );
        assert!(is_valid_kubeconfig_yaml(&placeholder));
        assert_eq!(
            validate_fetched_kubeconfig(&placeholder),
            Err("referenced user has no authentication configuration")
        );
        assert!(validate_fetched_kubeconfig(SAMPLE).is_ok());
        assert!(validate_fetched_kubeconfig(&SAMPLE.replace(
            "client-certificate-data: ZmFrZS1jZXJ0\n      client-key-data: ZmFrZS1rZXk=",
            "token: test-token",
        ))
        .is_ok());
        assert_eq!(
            validate_fetched_kubeconfig(&SAMPLE.replace("user: original-user", "user: missing")),
            Err("current context does not reference the cluster and user")
        );
    }

    #[tokio::test]
    async fn fetch_skips_unauthenticated_candidate_and_uses_next_path() {
        struct CandidateAuthRunner {
            calls: std::sync::Mutex<Vec<String>>,
        }
        #[async_trait]
        impl CommandRunner for CandidateAuthRunner {
            async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
                assert_eq!(bin, "sshpass");
                let cmd = args.last().unwrap().clone();
                let mut calls = self.calls.lock().unwrap();
                calls.push(cmd);
                let stdout = if calls.len() == 1 {
                    SAMPLE.replace(
                        "client-certificate-data: ZmFrZS1jZXJ0\n      client-key-data: ZmFrZS1rZXk=",
                        "{}",
                    )
                } else {
                    SAMPLE.to_string()
                };
                Ok(CommandOutput {
                    stdout,
                    stderr: String::new(),
                    success: true,
                })
            }
        }
        let profile = password_auth_profile("candidate-auth");
        let host = &profile.hosts[0];
        let runner = CandidateAuthRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let paths = ClusterDeckPaths::at(std::env::temp_dir().join("candidate-auth-test"));
        let fetched = fetch_remote_kubeconfig_content(
            &runner,
            &paths,
            &profile,
            host,
            "/etc/kubernetes/admin.conf",
            Some("test-password"),
        )
        .await
        .unwrap();
        assert_eq!(fetched, SAMPLE);
        let calls = runner.calls.lock().unwrap();
        assert_eq!(calls.len(), 2);
        assert!(calls[0].contains("/etc/kubernetes/admin.conf"));
        assert!(calls[1].contains("/etc/rancher/k3s/k3s.yaml"));
    }

    #[test]
    fn normalize_rejects_multi_cluster_kubeconfig() {
        let multi = SAMPLE.replace(
            "clusters:\n  - name: original-cluster",
            "clusters:\n  - name: original-cluster\n    cluster:\n      server: https://x\n  - name: second",
        );
        assert!(normalize(&multi, "cka").is_err());
    }

    #[tokio::test]
    async fn fetch_and_store_fetches_normalizes_and_writes_kubeconfig() {
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-kc-test-{}", std::process::id()));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = Profile {
            id: "cka".to_string(),
            name: "CKA Lab".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "root".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "m1".to_string(),
                local_path: "".to_string(),
                context: "cka".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };

        let runner = FakeSshRunner {
            sample_yaml: SAMPLE.to_string(),
            ssh_called: AtomicBool::new(false),
        };

        let summary = fetch_and_store(&runner, &paths, &profile, None)
            .await
            .unwrap();
        assert_eq!(summary.cluster_name, "cka");
        assert_eq!(summary.context_name, "cka");
        assert!(runner.ssh_called.load(Ordering::SeqCst));

        let stored_yaml = std::fs::read_to_string(paths.kubeconfig_file("cka")).unwrap();
        let value: serde_yaml::Value = serde_yaml::from_str(&stored_yaml).unwrap();
        assert_eq!(value["current-context"].as_str().unwrap(), "cka");

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    /// Captures bin/args/env for whichever command the fetch path invokes, so password-mode
    /// tests can assert on the actual argv/env instead of just the fetch result (Issue #26:
    /// no BatchMode, has accept-new, uses sshpass -e, password never in argv).
    #[allow(clippy::type_complexity)]
    struct CapturingSshRunner {
        sample_yaml: String,
        calls: std::sync::Mutex<Vec<(String, Vec<String>, Vec<(String, String)>)>>,
    }

    #[async_trait]
    impl CommandRunner for CapturingSshRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.run_with_env(bin, args, &[]).await
        }

        async fn run_with_env(
            &self,
            bin: &str,
            args: &[String],
            env: &[(String, String)],
        ) -> Result<CommandOutput, String> {
            self.calls
                .lock()
                .unwrap()
                .push((bin.to_string(), args.to_vec(), env.to_vec()));
            Ok(CommandOutput {
                stdout: self.sample_yaml.clone(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    fn password_auth_profile(id: &str) -> Profile {
        Profile {
            id: id.to_string(),
            name: "CKA Lab".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "root".to_string(),
                identity_file: None,
                auth: AuthMode::Password,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "m1".to_string(),
                local_path: "".to_string(),
                context: id.to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        }
    }

    #[tokio::test]
    async fn fetch_and_store_password_mode_uses_sshpass_without_batchmode() {
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-kc-test-pwd-{}", std::process::id()));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = password_auth_profile("cka-pwd");
        let secret = "super_secret_password_123";

        let runner = CapturingSshRunner {
            sample_yaml: SAMPLE.to_string(),
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let summary = fetch_and_store(&runner, &paths, &profile, Some(secret))
            .await
            .unwrap();
        assert_eq!(summary.cluster_name, "cka-pwd");

        let calls = runner.calls.lock().unwrap();
        assert_eq!(calls.len(), 1);
        let (bin, args, env) = &calls[0];
        assert_eq!(bin, "sshpass");
        assert!(args.contains(&"-e".to_string()));
        assert!(
            !args.contains(&"BatchMode=yes".to_string()),
            "BatchMode=yes would block the password prompt sshpass answers: {args:?}"
        );
        assert!(args.contains(&"PubkeyAuthentication=no".to_string()));
        assert!(
            args.contains(&"PreferredAuthentications=password,keyboard-interactive".to_string())
        );
        assert!(!args.contains(&secret.to_string()));
        assert!(env.contains(&("SSHPASS".to_string(), secret.to_string())));

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn fetch_and_store_rejects_unsafe_remote_path_without_invoking_runner() {
        // Sink-level defensive re-check (validate::is_safe_remote_path): a profile whose
        // remote_path carries a literal single quote (which would end the single-quoted shell
        // string build_candidate_read_cmd embeds it in early) must never reach that SSH argv,
        // even if it somehow bypassed store::upsert_profile's save-boundary check (e.g. a
        // profile loaded from disk, which is deliberately NOT re-validated on remote_path --
        // see validate.rs's validate_profile doc comment).
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-kc-test-unsafe-remote-path-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let mut profile = password_auth_profile("cka-unsafe-path");
        profile.kubeconfig.as_mut().unwrap().remote_path = "/tmp/'; rm -rf ~ #".to_string();

        let runner = CapturingSshRunner {
            sample_yaml: SAMPLE.to_string(),
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let err = fetch_and_store(&runner, &paths, &profile, Some("irrelevant"))
            .await
            .unwrap_err();
        assert!(err.contains("remote_path"));
        assert_eq!(runner.calls.lock().unwrap().len(), 0);

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn fetch_and_store_refuses_password_mode_with_a_bastion() {
        use crate::services::config::Bastion;
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-kc-test-pwd-bastion-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let mut profile = password_auth_profile("cka-pwd-bastion");
        profile.bastion = Some(Bastion {
            name: "b".to_string(),
            address: "10.0.0.10".to_string(),
            port: 22,
            user: "ubuntu".to_string(),
            identity_file: None,
        });

        let runner = CapturingSshRunner {
            sample_yaml: SAMPLE.to_string(),
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let err = fetch_and_store(&runner, &paths, &profile, Some("irrelevant"))
            .await
            .unwrap_err();
        assert!(err.contains("bastion"));
        // Must refuse before ever touching the network/runner: a jump hop without BatchMode
        // could otherwise leak the target's password to the bastion if its key auth failed.
        assert_eq!(runner.calls.lock().unwrap().len(), 0);

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn fetch_and_store_stops_candidate_loop_on_auth_failure() {
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-kc-test-auth-fail-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = password_auth_profile("cka-auth-fail");

        struct AuthFailingRunner {
            calls: std::sync::Mutex<usize>,
        }

        #[async_trait]
        impl CommandRunner for AuthFailingRunner {
            async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
                *self.calls.lock().unwrap() += 1;
                Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: "root@192.0.2.10: Permission denied (password).".to_string(),
                    success: false,
                })
            }

            async fn run_with_env(
                &self,
                bin: &str,
                args: &[String],
                _env: &[(String, String)],
            ) -> Result<CommandOutput, String> {
                self.run(bin, args).await
            }
        }

        // A one-letter password redacts letters inside "Permission denied"; classification
        // must not depend on the scrubbed text.
        for secret in ["wrong_password", "d", "ie"] {
            let runner = AuthFailingRunner {
                calls: std::sync::Mutex::new(0),
            };

            let err = fetch_and_store(&runner, &paths, &profile, Some(secret))
                .await
                .unwrap_err();
            if secret == "wrong_password" {
                assert!(err.contains("Permission denied"));
            }
            // There are 6 candidate paths total; a real auth failure must stop after the first one
            // rather than repeating a failed login 6x in a row (risks OpenSSH PerSourcePenalties or
            // fail2ban-style client lockout).
            assert_eq!(*runner.calls.lock().unwrap(), 1);
        }

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn fetch_and_store_keeps_trying_candidates_on_remote_command_permission_error() {
        // Issue #31: `cat: <path>: Permission denied` from the REMOTE COMMAND (e.g. a
        // root-owned candidate the connecting user can't read) is not an SSH auth failure and
        // must not abort the candidate-path loop early -- unlike the real auth-failure case
        // above, this must try every candidate.
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-kc-test-remote-perm-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = password_auth_profile("cka-remote-perm");
        let secret = "some_password";

        struct RemotePermissionDeniedRunner {
            calls: std::sync::Mutex<usize>,
        }

        #[async_trait]
        impl CommandRunner for RemotePermissionDeniedRunner {
            async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
                *self.calls.lock().unwrap() += 1;
                Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: "cat: /etc/kubernetes/admin.conf: Permission denied".to_string(),
                    success: false,
                })
            }

            async fn run_with_env(
                &self,
                bin: &str,
                args: &[String],
                _env: &[(String, String)],
            ) -> Result<CommandOutput, String> {
                self.run(bin, args).await
            }
        }

        let runner = RemotePermissionDeniedRunner {
            calls: std::sync::Mutex::new(0),
        };

        let err = fetch_and_store(&runner, &paths, &profile, Some(secret))
            .await
            .unwrap_err();
        // 6 unique candidate paths (the configured path de-dupes against one of the 6 built-in
        // candidates) must all have been tried, and the final error names them.
        assert_eq!(*runner.calls.lock().unwrap(), 6);
        assert!(err.contains("6 candidate path"));
        assert!(err.contains("/etc/kubernetes/admin.conf"));
        assert!(err.contains("Permission denied"));

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[test]
    fn build_candidate_read_cmd_expands_tilde_via_home_and_keeps_other_paths_single_quoted() {
        assert_eq!(
            build_candidate_read_cmd("~/.kube/config"),
            "sudo -n cat \"$HOME\"/'.kube/config' 2>/dev/null || cat \"$HOME\"/'.kube/config'"
        );
        assert_eq!(
            build_candidate_read_cmd("/etc/kubernetes/admin.conf"),
            "sudo -n cat '/etc/kubernetes/admin.conf' 2>/dev/null || cat '/etc/kubernetes/admin.conf'"
        );
    }

    #[tokio::test]
    async fn fetch_and_store_password_mode_without_password_fails_clearly() {
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-kc-test-pwd-missing-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = password_auth_profile("cka-pwd-missing");

        let runner = CapturingSshRunner {
            sample_yaml: SAMPLE.to_string(),
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let err = fetch_and_store(&runner, &paths, &profile, None)
            .await
            .unwrap_err();
        assert!(err.contains("password"));
        assert_eq!(runner.calls.lock().unwrap().len(), 0);

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn fetch_and_store_creates_destination_with_0600_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-kc-test-perms-{}", std::process::id()));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = Profile {
            id: "cka-perms".to_string(),
            name: "CKA Lab".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "root".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "m1".to_string(),
                local_path: "".to_string(),
                context: "cka-perms".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };

        let runner = FakeSshRunner {
            sample_yaml: SAMPLE.to_string(),
            ssh_called: AtomicBool::new(false),
        };

        fetch_and_store(&runner, &paths, &profile, None)
            .await
            .unwrap();

        let dest_path = paths.kubeconfig_file("cka-perms");
        let mode = std::fs::metadata(&dest_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    fn tunnel_server(raw: &str) -> (String, Option<String>) {
        let out =
            normalize_with_endpoint(raw, "lab", None, ApiEndpoint::Tunnel { local_port: 16500 })
                .unwrap();
        let v: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        (
            v["clusters"][0]["cluster"]["server"]
                .as_str()
                .unwrap()
                .to_string(),
            v["clusters"][0]["cluster"]["tls-server-name"]
                .as_str()
                .map(str::to_string),
        )
    }

    #[test]
    fn tunnel_endpoint_rewrites_loopback_server_and_sets_tls_server_name() {
        let raw = SAMPLE.replace("https://192.0.2.10:6443", "https://127.0.0.1:6443");
        assert_eq!(
            tunnel_server(&raw),
            (
                "https://127.0.0.1:16500".to_string(),
                Some("127.0.0.1".to_string())
            )
        );
    }

    #[test]
    fn tunnel_endpoint_rewrites_non_loopback_server() {
        let raw = SAMPLE.replace("https://192.0.2.10:6443", "https://10.20.30.10:6443");
        assert_eq!(
            tunnel_server(&raw),
            (
                "https://127.0.0.1:16500".to_string(),
                Some("10.20.30.10".to_string())
            )
        );
    }

    #[test]
    fn tunnel_endpoint_preserves_existing_tls_server_name() {
        let raw = SAMPLE
            .replace("https://192.0.2.10:6443", "https://10.20.30.10:6443")
            .replace(
                "      certificate-authority-data: ZmFrZS1jYQ==",
                "      certificate-authority-data: ZmFrZS1jYQ==\n      tls-server-name: kubernetes",
            );
        assert_eq!(
            tunnel_server(&raw),
            (
                "https://127.0.0.1:16500".to_string(),
                Some("kubernetes".to_string())
            )
        );
    }

    #[test]
    fn direct_endpoint_leaves_non_loopback_server_untouched() {
        let host = Host {
            name: "m1".to_string(),
            address: "10.0.0.11".to_string(),
            port: 22,
            user: "root".to_string(),
            identity_file: None,
            auth: AuthMode::Key,
        };
        let raw = SAMPLE.replace("https://192.0.2.10:6443", "https://10.20.30.10:6443");
        let out = normalize_with_host(&raw, "lab", Some(&host)).unwrap();
        let v: serde_yaml::Value = serde_yaml::from_str(&out).unwrap();
        assert_eq!(
            v["clusters"][0]["cluster"]["server"].as_str().unwrap(),
            "https://10.20.30.10:6443"
        );
    }

    #[test]
    fn original_api_target_parses_host_and_port_with_defaults() {
        let t = |url: &str| original_api_target(&SAMPLE.replace("https://192.0.2.10:6443", url));
        assert_eq!(
            t("https://127.0.0.1:6443").unwrap(),
            ("127.0.0.1".into(), 6443)
        );
        assert_eq!(t("https://10.0.0.10").unwrap(), ("10.0.0.10".into(), 443));
        assert_eq!(
            t("https://[fd00::10]:6443").unwrap(),
            ("fd00::10".into(), 6443)
        );
    }

    #[test]
    fn normalize_with_host_rewrites_loopback_and_adds_tls_server_name() {
        let loopback_sample = SAMPLE.replace("https://192.0.2.10:6443", "https://127.0.0.1:6443");
        let host = Host {
            name: "master-1".to_string(),
            address: "172.16.221.133".to_string(),
            port: 22,
            user: "vagrant".to_string(),
            identity_file: None,
            auth: AuthMode::Key,
        };

        let normalized = normalize_with_host(&loopback_sample, "dev-cluster", Some(&host)).unwrap();
        let value: serde_yaml::Value = serde_yaml::from_str(&normalized).unwrap();
        assert_eq!(
            value["clusters"][0]["cluster"]["server"].as_str().unwrap(),
            "https://172.16.221.133:6443"
        );
        // tls-server-name must be the ORIGINAL server host (127.0.0.1, guaranteed to be in the
        // cert since the fetched kubeconfig worked against it on the node) -- not the profile's
        // host label ("master-1"), which has no relation to the cluster's cert SANs.
        assert_eq!(
            value["clusters"][0]["cluster"]["tls-server-name"]
                .as_str()
                .unwrap(),
            "127.0.0.1"
        );
    }

    #[test]
    fn normalize_with_host_does_not_set_tls_server_name_when_host_unchanged() {
        // SAMPLE's server is already 192.0.2.10, and the host address matches it, so
        // rewrite_server_endpoint is a no-op -- tls-server-name must not be set.
        let host = Host {
            name: "master-1".to_string(),
            address: "192.0.2.10".to_string(),
            port: 22,
            user: "vagrant".to_string(),
            identity_file: None,
            auth: AuthMode::Key,
        };

        let normalized = normalize_with_host(SAMPLE, "dev-cluster", Some(&host)).unwrap();
        let value: serde_yaml::Value = serde_yaml::from_str(&normalized).unwrap();
        assert_eq!(
            value["clusters"][0]["cluster"]["server"].as_str().unwrap(),
            "https://192.0.2.10:6443"
        );
        assert!(value["clusters"][0]["cluster"]["tls-server-name"].is_null());
    }

    #[test]
    fn normalize_with_host_never_overrides_existing_tls_server_name() {
        let loopback_sample_with_tsn = SAMPLE
            .replace("https://192.0.2.10:6443", "https://127.0.0.1:6443")
            .replacen(
                "certificate-authority-data: ZmFrZS1jYQ==",
                "certificate-authority-data: ZmFrZS1jYQ==\n      tls-server-name: kubernetes.default.svc",
                1,
            );
        let host = Host {
            name: "master-1".to_string(),
            address: "172.16.221.133".to_string(),
            port: 22,
            user: "vagrant".to_string(),
            identity_file: None,
            auth: AuthMode::Key,
        };

        let normalized =
            normalize_with_host(&loopback_sample_with_tsn, "dev-cluster", Some(&host)).unwrap();
        let value: serde_yaml::Value = serde_yaml::from_str(&normalized).unwrap();
        assert_eq!(
            value["clusters"][0]["cluster"]["tls-server-name"]
                .as_str()
                .unwrap(),
            "kubernetes.default.svc"
        );
    }

    #[test]
    fn extract_url_host_parses_scheme_host_port() {
        assert_eq!(
            extract_url_host("https://127.0.0.1:6443"),
            Some("127.0.0.1".to_string())
        );
        assert_eq!(
            extract_url_host("https://192.0.2.10:6443/api"),
            Some("192.0.2.10".to_string())
        );
        assert_eq!(
            extract_url_host("https://cluster.example.com:6443"),
            Some("cluster.example.com".to_string())
        );
        assert_eq!(extract_url_host("not-a-url"), None);
    }

    #[test]
    fn rewrite_server_endpoint_does_not_match_127_0_0_10_as_loopback() {
        // Regression: a substring check (`contains("://127.0.0.1")`) would also match
        // "127.0.0.10", silently corrupting an already-reachable non-loopback server URL.
        assert_eq!(
            rewrite_server_endpoint("https://127.0.0.10:6443", "192.0.2.50"),
            "https://127.0.0.10:6443"
        );
        assert_eq!(
            rewrite_server_endpoint("https://127.0.0.1:6443", "192.0.2.50"),
            "https://192.0.2.50:6443"
        );
        assert_eq!(
            rewrite_server_endpoint("https://localhost:6443", "192.0.2.50"),
            "https://192.0.2.50:6443"
        );
    }

    #[tokio::test]
    async fn fetch_and_store_probes_later_candidate_when_configured_path_fails() {
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-kc-fallback-{}", std::process::id()));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = Profile {
            id: "candidate-test".to_string(),
            name: "Candidate Test".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "vagrant".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/missing/config".to_string(),
                control_plane: "m1".to_string(),
                local_path: "".to_string(),
                context: "candidate-test".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };

        struct CandidateRunner {
            successful_candidate: &'static str,
            sample_yaml: String,
            probed_paths: std::sync::Mutex<Vec<String>>,
        }

        #[async_trait]
        impl CommandRunner for CandidateRunner {
            async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
                if bin != "ssh" {
                    return Err(format!("unexpected command {bin}"));
                }
                let command = args.last().expect("ssh command argument");
                self.probed_paths.lock().unwrap().push(command.clone());
                let success = command.contains(self.successful_candidate);
                Ok(CommandOutput {
                    stdout: if success {
                        self.sample_yaml.clone()
                    } else {
                        String::new()
                    },
                    stderr: if success {
                        String::new()
                    } else {
                        "cat: /missing/config: No such file or directory".to_string()
                    },
                    success,
                })
            }
        }

        let runner = CandidateRunner {
            successful_candidate: "/etc/rancher/k3s/k3s.yaml",
            sample_yaml: SAMPLE.to_string(),
            probed_paths: std::sync::Mutex::new(Vec::new()),
        };

        let summary = fetch_and_store(&runner, &paths, &profile, None)
            .await
            .unwrap();
        assert_eq!(summary.cluster_name, "candidate-test");
        let probed_paths = runner.probed_paths.lock().unwrap();
        assert_eq!(probed_paths.len(), 2);
        assert!(probed_paths[0].contains("/missing/config"));
        assert!(probed_paths[1].contains("/etc/rancher/k3s/k3s.yaml"));

        let stored_yaml = std::fs::read_to_string(paths.kubeconfig_file("candidate-test")).unwrap();
        let value: serde_yaml::Value = serde_yaml::from_str(&stored_yaml).unwrap();
        assert_eq!(value["current-context"].as_str().unwrap(), "candidate-test");

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn fetch_and_store_with_empty_remote_path_probes_built_in_candidates_directly() {
        // An empty remote_path means "unconfigured" (is_safe_remote_path treats it as safe, and
        // the candidate-building step skips it rather than probing it as a literal path) -- the
        // very first SSH probe must already be a built-in candidate, not an empty-string path.
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-kc-empty-remote-path-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = Profile {
            id: "empty-path-test".to_string(),
            name: "Empty Path Test".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "vagrant".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "".to_string(),
                control_plane: "m1".to_string(),
                local_path: "".to_string(),
                context: "empty-path-test".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };

        struct ProbeCapturingRunner {
            sample_yaml: String,
            probed_paths: std::sync::Mutex<Vec<String>>,
        }

        #[async_trait]
        impl CommandRunner for ProbeCapturingRunner {
            async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
                if bin != "ssh" {
                    return Err(format!("unexpected command {bin}"));
                }
                let command = args.last().expect("ssh command argument");
                self.probed_paths.lock().unwrap().push(command.clone());
                Ok(CommandOutput {
                    stdout: self.sample_yaml.clone(),
                    stderr: String::new(),
                    success: true,
                })
            }
        }

        let runner = ProbeCapturingRunner {
            sample_yaml: SAMPLE.to_string(),
            probed_paths: std::sync::Mutex::new(Vec::new()),
        };

        fetch_and_store(&runner, &paths, &profile, None)
            .await
            .unwrap();
        let probed_paths = runner.probed_paths.lock().unwrap();
        assert_eq!(probed_paths.len(), 1);
        assert!(probed_paths[0].contains("/etc/rancher/k3s/k3s.yaml"));

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[test]
    fn backup_kubeconfig_file_moves_or_copies_correctly() {
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-bak-test-{}", std::process::id()));
        let kube_dir = temp_dir.join(".kube");
        let bak_dir = kube_dir.join("bak");
        std::fs::create_dir_all(&kube_dir).unwrap();
        let config_file = kube_dir.join("config");
        std::fs::write(&config_file, "dummy kubeconfig content").unwrap();

        // 1. Copy backup (move_file = false)
        let copy_res = backup_kubeconfig_file(&config_file, &bak_dir, false).unwrap();
        assert!(copy_res.backed_up);
        assert!(config_file.exists());
        let backup_path_str = copy_res.backup_path.unwrap();
        assert!(std::path::Path::new(&backup_path_str).exists());

        // 2. Move backup (move_file = true)
        let move_res = backup_kubeconfig_file(&config_file, &bak_dir, true).unwrap();
        assert!(move_res.backed_up);
        assert!(!config_file.exists());
        let move_path_str = move_res.backup_path.unwrap();
        assert!(std::path::Path::new(&move_path_str).exists());

        // 3. Backup on non-existent file
        let none_res = backup_kubeconfig_file(&config_file, &bak_dir, true).unwrap();
        assert!(!none_res.backed_up);

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[test]
    fn merge_yaml_kubeconfigs_merges_clusters_and_contexts() {
        let base = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://192.168.1.1:6443
  name: cluster-1
contexts:
- context:
    cluster: cluster-1
    user: user-1
  name: ctx-1
current-context: ctx-1
users:
- name: user-1
  user:
    token: token1
"#;

        let overlay = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://10.0.0.1:6443
  name: cluster-2
contexts:
- context:
    cluster: cluster-2
    user: user-2
  name: ctx-2
current-context: ctx-2
users:
- name: user-2
  user:
    token: token2
"#;

        let merged = merge_yaml_kubeconfigs(base, overlay, Some("ctx-2")).unwrap();
        let val: serde_yaml::Value = serde_yaml::from_str(&merged).unwrap();

        assert_eq!(val["clusters"].as_sequence().unwrap().len(), 2);
        assert_eq!(val["contexts"].as_sequence().unwrap().len(), 2);
        assert_eq!(val["users"].as_sequence().unwrap().len(), 2);
        assert_eq!(val["current-context"].as_str().unwrap(), "ctx-2");
    }

    #[test]
    fn merge_yaml_kubeconfigs_upserts_matching_names_and_preserves_unrelated_entries() {
        // Regression test for #27: kubectl's `config view --flatten` merge keeps the FIRST
        // occurrence of a duplicate name, so stale credentials/server data would win over the
        // freshly fetched profile entry. merge_yaml_kubeconfigs must instead replace the
        // matching-name entry with the overlay's (profile's) version, while leaving unrelated
        // entries untouched.
        let base = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://stale.example.com:6443
    certificate-authority-data: c3RhbGUtY2E=
  name: cka
- cluster:
    server: https://192.168.1.1:6443
  name: unrelated-cluster
contexts:
- context:
    cluster: cka
    user: cka
  name: cka
- context:
    cluster: unrelated-cluster
    user: unrelated-user
  name: unrelated-ctx
current-context: unrelated-ctx
users:
- name: cka
  user:
    token: stale-token
- name: unrelated-user
  user:
    token: unrelated-token
"#;

        let overlay = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://fresh.example.com:6443
    certificate-authority-data: ZnJlc2gtY2E=
  name: cka
contexts:
- context:
    cluster: cka
    user: cka
  name: cka
current-context: cka
users:
- name: cka
  user:
    token: fresh-token
"#;

        let merged = merge_yaml_kubeconfigs(base, overlay, Some("cka")).unwrap();
        let val: serde_yaml::Value = serde_yaml::from_str(&merged).unwrap();

        // Totals unchanged (upsert, not append): matching names replaced in place.
        assert_eq!(val["clusters"].as_sequence().unwrap().len(), 2);
        assert_eq!(val["contexts"].as_sequence().unwrap().len(), 2);
        assert_eq!(val["users"].as_sequence().unwrap().len(), 2);

        // Stale entry for "cka" is replaced with the fresh profile data.
        let clusters = val["clusters"].as_sequence().unwrap();
        let cka_cluster = clusters
            .iter()
            .find(|c| c["name"].as_str() == Some("cka"))
            .unwrap();
        assert_eq!(
            cka_cluster["cluster"]["server"].as_str().unwrap(),
            "https://fresh.example.com:6443"
        );
        assert_eq!(
            cka_cluster["cluster"]["certificate-authority-data"]
                .as_str()
                .unwrap(),
            "ZnJlc2gtY2E="
        );
        let users = val["users"].as_sequence().unwrap();
        let cka_user = users
            .iter()
            .find(|u| u["name"].as_str() == Some("cka"))
            .unwrap();
        assert_eq!(cka_user["user"]["token"].as_str().unwrap(), "fresh-token");

        // Unrelated cluster/context/user entries remain untouched.
        let unrelated_cluster = clusters
            .iter()
            .find(|c| c["name"].as_str() == Some("unrelated-cluster"))
            .unwrap();
        assert_eq!(
            unrelated_cluster["cluster"]["server"].as_str().unwrap(),
            "https://192.168.1.1:6443"
        );
        let unrelated_user = users
            .iter()
            .find(|u| u["name"].as_str() == Some("unrelated-user"))
            .unwrap();
        assert_eq!(
            unrelated_user["user"]["token"].as_str().unwrap(),
            "unrelated-token"
        );
        assert!(val["contexts"]
            .as_sequence()
            .unwrap()
            .iter()
            .any(|c| c["name"].as_str() == Some("unrelated-ctx")));

        assert_eq!(val["current-context"].as_str().unwrap(), "cka");
    }

    #[test]
    fn merge_yaml_kubeconfigs_treats_empty_base_as_empty_mapping() {
        // Regression test: an existing ~/.kube/config that is 0 bytes, whitespace, or
        // comments-only parses to `serde_yaml::Value::Null`, not an empty mapping. Without
        // special-casing Null, `as_mapping_mut()` returns None, every insert silently no-ops,
        // and the atomic write reports success while writing `null\n` and losing the profile
        // entry entirely. The merge must start from an empty mapping instead.
        let overlay = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://fresh.example.com:6443
  name: cka
contexts:
- context:
    cluster: cka
    user: cka
  name: cka
current-context: cka
users:
- name: cka
  user:
    token: fresh-token
"#;

        for empty_base in ["", "   \n", "# just a comment\n"] {
            let merged = merge_yaml_kubeconfigs(empty_base, overlay, Some("cka")).unwrap();
            let val: serde_yaml::Value = serde_yaml::from_str(&merged).unwrap();

            assert_eq!(val["clusters"].as_sequence().unwrap().len(), 1);
            assert_eq!(
                val["clusters"][0]["cluster"]["server"].as_str().unwrap(),
                "https://fresh.example.com:6443"
            );
            assert_eq!(val["contexts"][0]["name"].as_str().unwrap(), "cka");
            assert_eq!(
                val["users"][0]["user"]["token"].as_str().unwrap(),
                "fresh-token"
            );
            assert_eq!(val["current-context"].as_str().unwrap(), "cka");
        }
    }

    #[test]
    fn merge_yaml_kubeconfigs_rejects_non_mapping_base() {
        // A base that parses but isn't a mapping (a bare sequence, a scalar) isn't a kubeconfig
        // shape we can merge into; must fail before any write rather than silently "succeeding"
        // without merging anything.
        let overlay = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://fresh.example.com:6443
  name: cka
contexts:
- context:
    cluster: cka
    user: cka
  name: cka
current-context: cka
users:
- name: cka
  user:
    token: fresh-token
"#;

        for non_mapping_base in [
            "- just\n- a\n- list\n",
            "\"just a scalar string\"\n",
            "42\n",
        ] {
            let err = merge_yaml_kubeconfigs(non_mapping_base, overlay, Some("cka"))
                .expect_err("non-mapping base must be rejected");
            assert!(err.contains("mapping"), "unexpected error message: {err}");
        }
    }

    struct DummyKubeRunner;
    #[async_trait]
    impl CommandRunner for DummyKubeRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            Err("dummy runner does not run commands".to_string())
        }
        async fn run_with_env(
            &self,
            _bin: &str,
            _args: &[String],
            _env: &[(String, String)],
        ) -> Result<CommandOutput, String> {
            Err("dummy runner does not run commands".to_string())
        }
    }

    #[tokio::test]
    async fn merge_rejects_placeholder_without_touching_user_config() {
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-merge-placeholder-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        paths.ensure_dirs().unwrap();
        let profile = password_auth_profile("placeholder-merge");
        let placeholder = generate_default_kubeconfig(&profile).unwrap();
        std::fs::write(paths.kubeconfig_file(&profile.id), placeholder).unwrap();
        let user_config = temp_dir.join("user-config");
        let err = merge_profile_kubeconfig_to_file(
            &paths,
            &profile.id,
            &user_config,
            None,
            false,
            CurrentContext::Select,
        )
        .await
        .unwrap_err();
        assert!(err.contains("no authentication configuration"));
        assert!(!user_config.exists());
        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn merge_profile_kubeconfig_to_file_creates_and_merges() {
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-merge-test-{}", std::process::id()));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        paths.ensure_dirs().unwrap();

        let profile_id = "test-prof";
        let profile_kc_file = paths.kubeconfig_file(profile_id);
        std::fs::write(&profile_kc_file, SAMPLE).unwrap();

        let user_kube_dir = temp_dir.join(".kube");
        let user_kc_file = user_kube_dir.join("config");
        let bak_dir = user_kube_dir.join("bak");

        // 1. Target doesn't exist -> creates it
        let res1 = merge_profile_kubeconfig_to_file(
            &paths,
            profile_id,
            &user_kc_file,
            Some(&bak_dir),
            true,
            CurrentContext::Select,
        )
        .await
        .unwrap();

        assert!(res1.success);
        assert!(user_kc_file.exists());
        assert_eq!(res1.clusters_count, 1);

        // 2. Target exists -> merges into it
        let res2 = merge_profile_kubeconfig_to_file(
            &paths,
            profile_id,
            &user_kc_file,
            Some(&bak_dir),
            true,
            CurrentContext::Select,
        )
        .await
        .unwrap();

        assert!(res2.success);
        assert!(res2.backup.is_some());
        assert_eq!(res2.clusters_count, 1); // same profile replaced

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn merge_profile_kubeconfig_to_file_replaces_stale_entry_and_preserves_unrelated() {
        // Regression test for #27 at the merge_profile_kubeconfig_to_file level: an existing
        // ~/.kube/config already has a (stale) entry named after this profile, plus an unrelated
        // context from a different profile. After merging the freshly fetched profile
        // kubeconfig, the stale entry's server/credentials must be replaced by the fresh ones,
        // and the unrelated context must remain untouched.
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-merge-upsert-test-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        paths.ensure_dirs().unwrap();

        let profile_id = "cka";
        let fresh_profile_kc = r#"
apiVersion: v1
kind: Config
clusters:
- name: cka
  cluster:
    server: https://fresh.example.com:6443
    certificate-authority-data: ZnJlc2gtY2E=
contexts:
- name: cka
  context:
    cluster: cka
    user: cka
current-context: cka
users:
- name: cka
  user:
    client-certificate-data: ZnJlc2gtY2VydA==
    client-key-data: ZnJlc2gta2V5
"#;
        std::fs::write(paths.kubeconfig_file(profile_id), fresh_profile_kc).unwrap();

        let user_kube_dir = temp_dir.join(".kube");
        let user_kc_file = user_kube_dir.join("config");
        let bak_dir = user_kube_dir.join("bak");
        std::fs::create_dir_all(&user_kube_dir).unwrap();

        let stale_existing_config = r#"
apiVersion: v1
kind: Config
clusters:
- name: cka
  cluster:
    server: https://stale.example.com:6443
    certificate-authority-data: c3RhbGUtY2E=
- name: other-cluster
  cluster:
    server: https://other.example.com:6443
contexts:
- name: cka
  context:
    cluster: cka
    user: cka
- name: other-ctx
  context:
    cluster: other-cluster
    user: other-user
current-context: other-ctx
users:
- name: cka
  user:
    client-certificate-data: c3RhbGUtY2VydA==
    client-key-data: c3RhbGUta2V5
- name: other-user
  user:
    token: other-token
"#;
        std::fs::write(&user_kc_file, stale_existing_config).unwrap();

        let res = merge_profile_kubeconfig_to_file(
            &paths,
            profile_id,
            &user_kc_file,
            Some(&bak_dir),
            true,
            CurrentContext::Select,
        )
        .await
        .unwrap();

        assert!(res.success);
        assert_eq!(res.clusters_count, 2); // upsert in place, not appended
        assert_eq!(res.contexts_count, 2);

        let merged_raw = std::fs::read_to_string(&user_kc_file).unwrap();
        let val: serde_yaml::Value = serde_yaml::from_str(&merged_raw).unwrap();

        let clusters = val["clusters"].as_sequence().unwrap();
        let cka_cluster = clusters
            .iter()
            .find(|c| c["name"].as_str() == Some("cka"))
            .unwrap();
        assert_eq!(
            cka_cluster["cluster"]["server"].as_str().unwrap(),
            "https://fresh.example.com:6443"
        );
        assert_eq!(
            cka_cluster["cluster"]["certificate-authority-data"]
                .as_str()
                .unwrap(),
            "ZnJlc2gtY2E="
        );

        let users = val["users"].as_sequence().unwrap();
        let cka_user = users
            .iter()
            .find(|u| u["name"].as_str() == Some("cka"))
            .unwrap();
        assert_eq!(
            cka_user["user"]["client-key-data"].as_str().unwrap(),
            "ZnJlc2gta2V5"
        );

        // Unrelated entries from the other profile are untouched.
        let other_cluster = clusters
            .iter()
            .find(|c| c["name"].as_str() == Some("other-cluster"))
            .unwrap();
        assert_eq!(
            other_cluster["cluster"]["server"].as_str().unwrap(),
            "https://other.example.com:6443"
        );
        let other_user = users
            .iter()
            .find(|u| u["name"].as_str() == Some("other-user"))
            .unwrap();
        assert_eq!(other_user["user"]["token"].as_str().unwrap(), "other-token");
        assert!(val["contexts"]
            .as_sequence()
            .unwrap()
            .iter()
            .any(|c| c["name"].as_str() == Some("other-ctx")));

        assert_eq!(val["current-context"].as_str().unwrap(), "cka");

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn merge_profile_kubeconfig_to_file_rejects_non_mapping_existing_config_without_writing()
    {
        // Regression test: if the existing ~/.kube/config parses as YAML but isn't a mapping
        // (e.g. corrupted to a bare list), the merge must fail loudly instead of silently
        // "succeeding" while dropping the overlay, and it must leave the file byte-for-byte
        // untouched (no atomic write happens).
        let temp_dir = std::env::temp_dir().join(format!(
            "clusterdeck-merge-nonmapping-test-{}",
            std::process::id()
        ));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        paths.ensure_dirs().unwrap();

        let profile_id = "cka";
        let fresh_profile_kc = r#"
apiVersion: v1
kind: Config
clusters:
- name: cka
  cluster:
    server: https://fresh.example.com:6443
contexts:
- name: cka
  context:
    cluster: cka
    user: cka
current-context: cka
users:
- name: cka
  user:
    token: fresh-token
"#;
        std::fs::write(paths.kubeconfig_file(profile_id), fresh_profile_kc).unwrap();

        let user_kube_dir = temp_dir.join(".kube");
        let user_kc_file = user_kube_dir.join("config");
        let bak_dir = user_kube_dir.join("bak");
        std::fs::create_dir_all(&user_kube_dir).unwrap();

        let non_mapping_existing = "- just\n- a\n- list\n";
        std::fs::write(&user_kc_file, non_mapping_existing).unwrap();

        let err = merge_profile_kubeconfig_to_file(
            &paths,
            profile_id,
            &user_kc_file,
            Some(&bak_dir),
            true,
            CurrentContext::Select,
        )
        .await
        .expect_err("non-mapping existing kubeconfig must be rejected");
        assert!(err.contains("mapping"), "unexpected error message: {err}");

        let raw_after = std::fs::read_to_string(&user_kc_file).unwrap();
        assert_eq!(
            raw_after, non_mapping_existing,
            "file must be left untouched on error"
        );

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[tokio::test]
    async fn ensure_profile_kubeconfig_generates_when_absent() {
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-ensure-test-{}", std::process::id()));
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profile = Profile {
            id: "cka-lab".to_string(),
            name: "CKA Lab".to_string(),
            hosts: vec![Host {
                name: "cka-m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "vagrant".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "cka-m1".to_string(),
                local_path: "".to_string(),
                context: "cka-lab".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };

        let runner = DummyKubeRunner;
        let dest = ensure_profile_kubeconfig(&runner, &paths, &profile)
            .await
            .unwrap();
        assert!(dest.exists());

        let raw = std::fs::read_to_string(&dest).unwrap();
        let val: serde_yaml::Value = serde_yaml::from_str(&raw).unwrap();
        assert_eq!(val["current-context"].as_str().unwrap(), "cka-lab");
        let server = val["clusters"][0]["cluster"]["server"].as_str().unwrap();
        assert_eq!(server, "https://192.0.2.10:6443");

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[test]
    fn is_safe_filename_validates_correctly() {
        assert!(is_safe_filename("config.20260919_150000"));
        assert!(is_safe_filename("config-backup.yaml"));
        assert!(!is_safe_filename(""));
        assert!(!is_safe_filename("../config"));
        assert!(!is_safe_filename("config/foo"));
        assert!(!is_safe_filename("config\\foo"));
        assert!(!is_safe_filename("config with spaces"));
    }

    #[test]
    fn context_management_helpers_work_on_yaml() {
        let sample_config = r#"
apiVersion: v1
clusters:
- cluster:
    server: https://1.1.1.1:6443
  name: c1
- cluster:
    server: https://2.2.2.2:6443
  name: c2
contexts:
- context:
    cluster: c1
    user: u1
  name: ctx1
- context:
    cluster: c2
    user: u2
  name: ctx2
current-context: ctx1
users:
- name: u1
  user: {}
- name: u2
  user: {}
"#;
        let temp_dir =
            std::env::temp_dir().join(format!("clusterdeck-ctx-test-{}", std::process::id()));
        let config_path = temp_dir.join("config");
        std::fs::create_dir_all(&temp_dir).unwrap();
        std::fs::write(&config_path, sample_config).unwrap();

        // Test changing current-context via YAML manipulation
        let mut val: serde_yaml::Value = serde_yaml::from_str(sample_config).unwrap();
        val.as_mapping_mut().unwrap().insert(
            serde_yaml::Value::String("current-context".to_string()),
            serde_yaml::Value::String("ctx2".to_string()),
        );
        let updated = serde_yaml::to_string(&val).unwrap();
        assert!(updated.contains("current-context: ctx2"));

        std::fs::remove_dir_all(&temp_dir).ok();
    }

    #[test]
    fn generate_default_kubeconfig_pins_exact_output_for_non_loopback_host() {
        // Characterization test: pins generate_default_kubeconfig's exact current output for a
        // profile whose control-plane host has a non-loopback address. No tls-server-name: this
        // placeholder has no fetched kubeconfig to derive a known-good original host from (see
        // DefaultKubeconfigDoc's doc comment), and insecure-skip-tls-verify is always true here
        // anyway.
        let profile = Profile {
            id: "cka".to_string(),
            name: "CKA Lab".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "192.0.2.10".to_string(),
                port: 22,
                user: "root".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "m1".to_string(),
                local_path: "".to_string(),
                context: "cka".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        let generated = generate_default_kubeconfig(&profile).unwrap();
        let expected = r#"apiVersion: v1
kind: Config
clusters:
- name: cka
  cluster:
    server: https://192.0.2.10:6443
    insecure-skip-tls-verify: true
contexts:
- name: cka
  context:
    cluster: cka
    user: cka
current-context: cka
users:
- name: cka
  user: {}
"#;
        assert_eq!(generated, expected);
    }

    #[test]
    fn generate_default_kubeconfig_pins_exact_output_for_no_hosts() {
        // Characterization test: pins generate_default_kubeconfig's exact current output for a
        // profile with no hosts (falls back to 127.0.0.1, no tls-server-name).
        let profile = Profile {
            id: "empty-profile".to_string(),
            name: "Empty".to_string(),
            hosts: vec![],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: None,
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        let generated = generate_default_kubeconfig(&profile).unwrap();
        let expected = r#"apiVersion: v1
kind: Config
clusters:
- name: empty-profile
  cluster:
    server: https://127.0.0.1:6443
    insecure-skip-tls-verify: true
contexts:
- name: empty-profile
  context:
    cluster: empty-profile
    user: empty-profile
current-context: empty-profile
users:
- name: empty-profile
  user: {}
"#;
        assert_eq!(generated, expected);
    }

    fn insecure_sample(value: &str) -> String {
        SAMPLE.replace(
            "      certificate-authority-data: ZmFrZS1jYQ==",
            &format!(
                "      certificate-authority-data: ZmFrZS1jYQ==\n      insecure-skip-tls-verify: {value}"
            ),
        )
    }

    #[test]
    fn tunnel_requires_a_pinned_cluster_ca() {
        let no_ca = SAMPLE.replace("      certificate-authority-data: ZmFrZS1jYQ==\n", "");
        assert_ne!(no_ca, SAMPLE, "fixture must contain the CA line");
        let err = normalize_with_endpoint(
            &no_ca,
            "lab",
            None,
            ApiEndpoint::Tunnel { local_port: 16500 },
        )
        .unwrap_err();
        assert!(err.contains("no inline cluster CA"), "{err}");
        assert!(normalize_with_endpoint(&no_ca, "lab", None, ApiEndpoint::Direct).is_ok());

        let file_ca = SAMPLE.replace(
            "certificate-authority-data: ZmFrZS1jYQ==",
            "certificate-authority: /etc/ca.crt",
        );
        assert!(tunnel_refusal_for_yaml(&file_ca).is_some());

        let empty_ca = SAMPLE.replace("ZmFrZS1jYQ==", "\"\"");
        assert!(tunnel_refusal_for_yaml(&empty_ca).is_some());
        assert_eq!(
            tunnel_refusal_for_yaml("{not: [valid"),
            Some(UNREADABLE_TUNNEL_REFUSAL)
        );
        assert_eq!(tunnel_refusal_for_yaml(SAMPLE), None);
    }

    #[test]
    fn tunnel_normalize_refuses_insecure_skip_tls_verify() {
        for v in ["true", "\"true\"", "\"True\"", "yes", "on", "Y", "1"] {
            let err = normalize_with_endpoint(
                &insecure_sample(v),
                "lab",
                None,
                ApiEndpoint::Tunnel { local_port: 16500 },
            )
            .unwrap_err();
            assert!(err.contains("insecure-skip-tls-verify"), "{v}: {err}");
        }
        // Direct and `false` are unaffected.
        assert!(normalize_with_endpoint(
            &insecure_sample("true"),
            "lab",
            None,
            ApiEndpoint::Direct
        )
        .is_ok());
        for v in ["false", "\"false\"", "no", "off"] {
            assert!(
                normalize_with_endpoint(
                    &insecure_sample(v),
                    "lab",
                    None,
                    ApiEndpoint::Tunnel { local_port: 16500 }
                )
                .is_ok(),
                "{v} must be treated as verifying TLS"
            );
        }
    }

    #[test]
    fn retarget_is_a_noop_on_insecure_kubeconfig() {
        for v in ["true", "\"true\""] {
            let path = std::env::temp_dir().join(format!(
                "clusterdeck-retarget-insecure-{}-{}.yaml",
                std::process::id(),
                v.len()
            ));
            let raw =
                insecure_sample(v).replace("https://192.0.2.10:6443", "https://127.0.0.1:16443");
            std::fs::write(&path, &raw).unwrap();
            assert!(!retarget_tunnel_port(&path, 16500).unwrap());
            assert_eq!(std::fs::read_to_string(&path).unwrap(), raw);
            std::fs::remove_file(&path).ok();
        }
    }

    #[test]
    fn retarget_is_a_noop_on_kubeconfig_without_inline_ca() {
        let path = std::env::temp_dir().join(format!(
            "clusterdeck-retarget-noca-{}.yaml",
            std::process::id()
        ));
        let raw = SAMPLE
            .replace("      certificate-authority-data: ZmFrZS1jYQ==\n", "")
            .replace("https://192.0.2.10:6443", "https://127.0.0.1:16443");
        std::fs::write(&path, &raw).unwrap();
        assert!(!retarget_tunnel_port(&path, 16500).unwrap());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), raw);
        std::fs::remove_file(&path).ok();
    }

    struct SpawnCountingRunner {
        inner: FakeSshRunner,
        spawns: std::sync::atomic::AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for SpawnCountingRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.inner.run(bin, args).await
        }
        async fn spawn_background(
            &self,
            _bin: &str,
            _args: &[String],
        ) -> Result<Box<dyn crate::services::process::BackgroundProcess>, String> {
            self.spawns.fetch_add(1, Ordering::SeqCst);
            Err("spawn must not be reached".to_string())
        }
    }

    fn tunnel_lab_profile(with_bastion: bool) -> Profile {
        let mut profile = Profile {
            id: "lab".to_string(),
            name: "Lab".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "10.0.0.10".to_string(),
                port: 22,
                user: "root".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: Some(crate::services::config::Bastion {
                name: "bastion".to_string(),
                address: "203.0.113.5".to_string(),
                port: 22,
                user: "ops".to_string(),
                identity_file: None,
            }),
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "m1".to_string(),
                local_path: String::new(),
                context: "lab".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        if !with_bastion {
            profile.bastion = None;
        }
        profile
    }

    /// Runs fetch_and_store over `yaml` with a stale persisted tunnel target; returns
    /// (result, spawn attempts, target still persisted).
    async fn fetch_with_stale_target(
        name: &str,
        yaml: String,
        with_bastion: bool,
    ) -> (Result<KubeconfigSummary, String>, usize, bool) {
        let paths = ClusterDeckPaths::at(
            std::env::temp_dir().join(format!("clusterdeck-kc-{name}-{}", std::process::id())),
        );
        crate::services::state::save_tunnel_target(
            &paths,
            "lab",
            &crate::services::tunnel::TunnelTarget {
                host: "127.0.0.1".to_string(),
                port: 6443,
            },
        )
        .unwrap();
        let runner = SpawnCountingRunner {
            inner: FakeSshRunner {
                sample_yaml: yaml,
                ssh_called: AtomicBool::new(false),
            },
            spawns: std::sync::atomic::AtomicUsize::new(0),
        };
        let result =
            fetch_and_store(&runner, &paths, &tunnel_lab_profile(with_bastion), None).await;
        let kept = crate::services::state::get_tunnel_target(&paths, "lab")
            .unwrap()
            .is_some();
        std::fs::remove_dir_all(&paths.base).ok();
        (result, runner.spawns.load(Ordering::SeqCst), kept)
    }

    #[tokio::test]
    async fn fetch_and_store_rejected_fetch_spawns_nothing_and_keeps_existing_state() {
        // The fetch itself rejects a multi-cluster or unparseable kubeconfig before any tunnel
        // decision; the stored file is untouched, so the existing tunnel state stays consistent.
        let multi = SAMPLE.replace(
            "contexts:",
            "  - name: second\n    cluster:\n      server: https://192.0.2.11:6443\n      certificate-authority-data: ZmFrZS1jYQ==\ncontexts:",
        );
        for (name, yaml) in [
            ("multi", multi),
            ("garbage", "clusters: [unclosed".to_string()),
        ] {
            let (result, spawns, kept) = fetch_with_stale_target(name, yaml, true).await;
            assert!(result.is_err(), "{name}");
            assert_eq!(spawns, 0, "{name}");
            assert!(kept, "{name}");
        }
    }

    #[tokio::test]
    async fn fetch_and_store_refuses_tunnel_without_inline_ca() {
        let no_ca = SAMPLE.replace("      certificate-authority-data: ZmFrZS1jYQ==\n", "");
        let (result, spawns, kept) = fetch_with_stale_target("noca", no_ca, true).await;
        assert!(result
            .unwrap()
            .tunnel_error
            .unwrap()
            .contains("no inline cluster CA"));
        assert_eq!(spawns, 0);
        assert!(!kept);
    }

    #[tokio::test]
    async fn fetch_and_store_leaves_tunnel_state_alone_for_direct_profiles() {
        let (result, spawns, kept) =
            fetch_with_stale_target("direct", insecure_sample("true"), false).await;
        assert!(result.unwrap().tunnel_error.is_none());
        assert_eq!(spawns, 0);
        assert!(kept, "direct profiles never touch tunnel state");
    }

    #[tokio::test]
    async fn fetch_and_store_does_not_tunnel_an_insecure_kubeconfig() {
        let paths = ClusterDeckPaths::at(
            std::env::temp_dir().join(format!("clusterdeck-kc-insecure-{}", std::process::id())),
        );
        let profile = Profile {
            id: "lab".to_string(),
            name: "Lab".to_string(),
            hosts: vec![Host {
                name: "m1".to_string(),
                address: "10.0.0.10".to_string(),
                port: 22,
                user: "root".to_string(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: Some(crate::services::config::Bastion {
                name: "bastion".to_string(),
                address: "203.0.113.5".to_string(),
                port: 22,
                user: "ops".to_string(),
                identity_file: None,
            }),
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: "/etc/kubernetes/admin.conf".to_string(),
                control_plane: "m1".to_string(),
                local_path: String::new(),
                context: "lab".to_string(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        // A target persisted by an earlier, secure fetch must not survive the refusal.
        crate::services::state::save_tunnel_target(
            &paths,
            "lab",
            &crate::services::tunnel::TunnelTarget {
                host: "127.0.0.1".to_string(),
                port: 6443,
            },
        )
        .unwrap();
        let runner = SpawnCountingRunner {
            inner: FakeSshRunner {
                sample_yaml: insecure_sample("\"true\""),
                ssh_called: AtomicBool::new(false),
            },
            spawns: std::sync::atomic::AtomicUsize::new(0),
        };
        let summary = fetch_and_store(&runner, &paths, &profile, None)
            .await
            .unwrap();
        assert_eq!(runner.spawns.load(Ordering::SeqCst), 0);
        assert!(summary.tunnel_error.unwrap().contains("API tunnel refused"));
        let written = std::fs::read_to_string(paths.kubeconfig_file("lab")).unwrap();
        assert!(!written.contains("127.0.0.1"), "{written}");
        assert_eq!(
            crate::services::state::get_tunnel_target(&paths, "lab").unwrap(),
            None
        );
        std::fs::remove_dir_all(&paths.base).ok();
    }
}
