#![allow(dead_code)]

use crate::services::config::{AuthMode, Bastion, Host};
use crate::services::process::{CommandLimits, CommandOutput, CommandRunner};
use crate::services::recreate;
use crate::services::validate::{is_safe_known_hosts_path, is_safe_ssh_identifier};
use serde::Serialize;
use tokio::sync::Mutex;

/// Serializes `ssh-keygen -R` across concurrent probes. It rewrites known_hosts via temp file +
/// rename, so parallel runs on the same file lose each other's removals (last renamer wins) and
/// leave `known_hosts.XXXXXXXXXX` temp files behind. A concurrent ssh accept-new append can still
/// be lost during a prune's rename; that is harmless because TOFU re-adds it.
static KNOWN_HOSTS_PRUNE_LOCK: Mutex<()> = Mutex::const_new(());

#[derive(Debug, Clone, Serialize)]
pub struct ProbeResult {
    pub host: String,
    pub reachable: bool,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct BootstrapResult {
    pub host: String,
    pub key_deployed: bool,
    pub verified: bool,
    pub detail: String,
}

/// Pushes the SSH options shared by every connection path: a short connect timeout,
/// trust-on-first-use host key acceptance (required because ClusterDeck's whole use case is
/// frequently recreated VMs, which by definition are hosts SSH has never seen before -- see
/// AGENTS.md Security Rules), the target port, and an identity file when one is configured.
/// Deliberately excludes `-o BatchMode=yes`: that flag is not always wanted (see
/// probe_password_auth), so callers that need it push it themselves before calling this.
fn push_connection_options(args: &mut Vec<String>, host: &Host) {
    args.push("-o".to_string());
    args.push("ConnectTimeout=5".to_string());
    args.push("-o".to_string());
    args.push("StrictHostKeyChecking=accept-new".to_string());
    args.push("-p".to_string());
    args.push(host.port.to_string());

    if let Some(identity) = &host.identity_file {
        if !identity.is_empty() {
            args.push("-i".to_string());
            args.push(identity.clone());
        }
    }
}

/// W2A-D1: BatchMode connections also carry a keepalive and a single connection attempt.
/// Reason: an established session to a hung VM must die on its own instead of waiting forever.
/// Cost: a link silent for ~10s (ServerAliveInterval x CountMax) is dropped. The handshake itself
/// is not covered by keepalives, so `run_with_host_key_retry` also bounds each process (W2A-D2).
/// Escape hatch: raise CountMax here; a user's ssh_config cannot override command-line options.
const BATCH_KEEPALIVE_OPTIONS: [&str; 3] = [
    "ServerAliveInterval=5",
    "ServerAliveCountMax=2",
    "ConnectionAttempts=1",
];

/// Quotes one ProxyCommand word. OpenSSH expands `%` tokens in ProxyCommand and then runs it via
/// `/bin/sh -c`, so a profile value reaching it must be `%`-escaped and single-quoted --
/// `is_safe_ssh_identifier` does not exclude shell metacharacters (`;`, `$`, spaces). `-i` still
/// gets tilde expansion because ssh expands `~` in identity paths itself, not the shell.
pub(crate) fn quote_proxy_command_word(s: &str) -> String {
    format!("'{}'", s.replace('%', "%%").replace('\'', r"'\''"))
}

/// Pushes the bastion hop as `-o ProxyCommand=ssh ... -W %h:%p user@bastion`. Deliberately not
/// `-J`/`ProxyJump`: the jump connection those spawn never receives the outer invocation's `-i`,
/// so the bastion's own `identity_file` was silently ignored and the hop failed with
/// `Permission denied (publickey)` unless the key happened to be loaded in ssh-agent. The hop
/// also runs in BatchMode, so a rejected bastion login can never fall through to an interactive
/// prompt (which sshpass would otherwise answer with the target's password).
fn push_bastion_proxy_command(args: &mut Vec<String>, b: &Bastion) {
    let mut words = vec![
        "ssh".to_string(),
        "-o".to_string(),
        "BatchMode=yes".to_string(),
        "-o".to_string(),
        "ConnectTimeout=5".to_string(),
        "-o".to_string(),
        "StrictHostKeyChecking=accept-new".to_string(),
        "-p".to_string(),
        b.port.to_string(),
    ];
    for option in BATCH_KEEPALIVE_OPTIONS {
        words.push("-o".to_string());
        words.push(option.to_string());
    }
    if let Some(identity) = b.identity_file.as_deref().filter(|i| !i.is_empty()) {
        // IdentitiesOnly keeps agent keys from exhausting the bastion's MaxAuthTries before the
        // configured key is offered.
        words.push("-o".to_string());
        words.push("IdentitiesOnly=yes".to_string());
        words.push("-i".to_string());
        words.push(quote_proxy_command_word(identity));
    }
    // Bracketed like OpenSSH's own ProxyJump expansion: a bare IPv6 target would make
    // `-W addr:port` ambiguous.
    words.push("-W".to_string());
    words.push("'[%h]:%p'".to_string());
    words.push("--".to_string());
    words.push(quote_proxy_command_word(&format!(
        "{}@{}",
        b.user, b.address
    )));

    args.push("-o".to_string());
    args.push(format!("ProxyCommand={}", words.join(" ")));
}

/// Forces an sshpass-driven connection down the password-only path. Without this, ssh tries
/// its normal auth order first: a configured/default identity file (possibly
/// passphrase-protected) or an agent key. If that key exists but is locked, ssh prints
/// "Enter passphrase for key ..." and waits on stdin forever -- sshpass has nothing to answer
/// that prompt with (it only feeds SSHPASS in response to a *password* prompt), so the process
/// hangs indefinitely instead of falling through to password auth. Forcing
/// PreferredAuthentications=password,keyboard-interactive and disabling pubkey auth removes
/// that hang risk entirely.
pub fn push_password_auth_options(args: &mut Vec<String>) {
    args.push("-o".to_string());
    args.push("PubkeyAuthentication=no".to_string());
    args.push("-o".to_string());
    args.push("PreferredAuthentications=password,keyboard-interactive".to_string());
    args.push("-o".to_string());
    args.push("NumberOfPasswordPrompts=1".to_string());
}

/// Upper bound for a single password-mode sshpass invocation (probe/deploy/fetch). The option
/// hardening above should make auth resolve in a few seconds, but this is the last line of
/// defense against an unanticipated prompt hanging `connect_profile`'s `join_all` forever.
/// `run_with_host_key_retry` can issue up to two real attempts (initial + post-prune retry), so
/// 30s comfortably covers both even with a slow remote.
const PASSWORD_AUTH_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// W2A-D2: upper bound per key-auth ssh process, direct and through a bastion (two handshakes).
/// Reason: TCP can be open while the banner/kex of a hung VM never completes. Cost: a healthy
/// but slower host is reported as hung. Escape hatch: raise these constants.
const DIRECT_SSH_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);
const BASTION_SSH_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// The error `CommandRunner::run_bounded` implementations return when their limit expires.
const RUNNER_TIMEOUT_ERROR: &str = "command timed out";

fn handshake_timeout_message(host: &Host, bastion: Option<&Bastion>) -> String {
    let via = if bastion.is_some() {
        " (or its bastion is unresponsive)"
    } else {
        ""
    };
    format!(
        "SSH to {} timed out during the handshake — the VM may be hung (high CPU){via}; try restarting it",
        host.name
    )
}

/// D-TCC: macOS asks the user before an app (and the ssh it spawns) opens a file in ~/Documents,
/// ~/Desktop or ~/Downloads; until they answer, ssh blocks in open() on the key and the runner
/// times out exactly like a hung VM. Reason: a fresh ad-hoc-signed build lost its grant and
/// Connect said "the VM may be hung" for a healthy VM. Cost: a really hung VM whose key sits in
/// such a folder gets the permission hint first. Escape hatch: keep keys outside these folders.
const TCC_PROTECTED_FOLDERS: [&str; 3] = ["Documents", "Desktop", "Downloads"];

fn tcc_protected_folder(path: &str, home: &str) -> Option<&'static str> {
    let home = home.trim_end_matches('/');
    let rest = match path.strip_prefix("~/") {
        Some(rest) => rest,
        None if home.is_empty() => return None,
        None => path.strip_prefix(home)?.strip_prefix('/')?,
    };
    let top = rest.split('/').find(|part| !part.is_empty())?;
    // APFS is case-insensitive by default, so ~/documents is the same protected folder.
    TCC_PROTECTED_FOLDERS
        .iter()
        .copied()
        .find(|f| f.eq_ignore_ascii_case(top))
}

/// The message for a runner-enforced timeout (ssh printed nothing). Unlike an OpenSSH timeout
/// (`map_hung_output`), this can also mean ssh never got past reading its key (D-TCC).
fn runner_timeout_message(host: &Host, bastion: Option<&Bastion>, home: &str) -> String {
    let folder = host
        .identity_file
        .iter()
        .chain(bastion.and_then(|b| b.identity_file.as_ref()))
        .find_map(|key| tcc_protected_folder(key, home));
    match folder {
        Some(folder) => {
            let via = if bastion.is_some() {
                " (or its bastion is unresponsive)"
            } else {
                ""
            };
            format!(
                "SSH to {} timed out during the handshake — macOS may be waiting for you to allow \
             ClusterDeck to read an SSH key in ~/{folder} (System Settings › Privacy & Security › \
             Files & Folders); otherwise the VM may be hung (high CPU){via}, try restarting it",
                host.name
            )
        }
        None => handshake_timeout_message(host, bastion),
    }
}

/// OpenSSH's own wording for a stalled banner/kex or an unanswered keepalive. A plain TCP
/// "Operation timed out" (host down) is deliberately not matched.
fn is_hung_ssh_stderr(stderr: &str) -> bool {
    stderr.contains("timed out during banner exchange")
        || (stderr.contains("Timeout, server ") && stderr.contains("not responding"))
}

fn map_hung_output(
    result: Result<CommandOutput, String>,
    host: &Host,
    bastion: Option<&Bastion>,
) -> Result<CommandOutput, String> {
    match result {
        Ok(out) if !out.success && is_hung_ssh_stderr(&out.stderr) => {
            Err(handshake_timeout_message(host, bastion))
        }
        other => other,
    }
}

/// One process, killed after `limit`. The outer `timeout` also covers runners whose
/// `run_bounded` ignores limits.
async fn run_once(
    runner: &dyn CommandRunner,
    bin: &str,
    args: &[String],
    env: &[(String, String)],
    limit: std::time::Duration,
) -> Result<CommandOutput, String> {
    let limits = CommandLimits {
        timeout: limit,
        ..CommandLimits::default()
    };
    let run = async {
        if env.is_empty() {
            runner.run_bounded(bin, args, limits).await
        } else {
            runner.run_bounded_with_env(bin, args, env, limits).await
        }
    };
    tokio::time::timeout(limit, run)
        .await
        .unwrap_or_else(|_| Err(RUNNER_TIMEOUT_ERROR.to_string()))
}

/// Same as `run_with_host_key_retry`, bounded overall by `PASSWORD_AUTH_TIMEOUT`. `SystemRunner`
/// constructs its child processes with `kill_on_drop(true)` (see `services/process.rs`), so
/// timing out here actually terminates the hung child rather than leaving it running.
///
/// The returned output is password-scrubbed. The `bool` is the auth-failure classification taken
/// BEFORE scrubbing: a short password (e.g. "d") also redacts letters of "Permission denied", so
/// callers must not classify the scrubbed stderr themselves.
pub async fn run_with_host_key_retry_timed(
    runner: &dyn CommandRunner,
    bin: &str,
    args: &[String],
    env: &[(String, String)],
    host: &Host,
    bastion: Option<&Bastion>,
) -> Result<(CommandOutput, bool), String> {
    let attempt = run_attempts(runner, bin, args, env, host, bastion, PASSWORD_AUTH_TIMEOUT);
    match tokio::time::timeout(PASSWORD_AUTH_TIMEOUT, attempt).await {
        Ok(Err(e)) if e == RUNNER_TIMEOUT_ERROR => {}
        Ok(result) => {
            return map_hung_output(result, host, bastion).map(|o| {
                let auth_failed = !o.success && is_auth_failure_error(&o.stderr);
                (scrub_password(o, env), auth_failed)
            })
        }
        Err(_) => {}
    }
    Err(format!(
        "{bin} timed out after {}s (likely waiting on an unexpected prompt or a hung VM)",
        PASSWORD_AUTH_TIMEOUT.as_secs()
    ))
}

/// A server can echo the password it was given, and this output reaches progress messages and
/// errors (ADR-0017 D3). A successful stdout is left alone: it is the fetched content.
fn scrub_password(mut output: CommandOutput, env: &[(String, String)]) -> CommandOutput {
    for (_, secret) in env.iter().filter(|(k, v)| k == "SSHPASS" && !v.is_empty()) {
        output.stderr = output.stderr.replace(secret.as_str(), "***");
        if !output.success {
            output.stdout = output.stdout.replace(secret.as_str(), "***");
        }
    }
    output
}

pub fn build_ssh_target_args(
    host: &Host,
    bastion: Option<&Bastion>,
    extra: &[&str],
) -> Vec<String> {
    let mut args = vec!["-o".to_string(), "BatchMode=yes".to_string()];
    for option in BATCH_KEEPALIVE_OPTIONS {
        args.push("-o".to_string());
        args.push(option.to_string());
    }
    push_connection_options(&mut args, host);

    if let Some(b) = bastion {
        push_bastion_proxy_command(&mut args, b);
    }

    args.push("--".to_string());
    args.push(format!("{}@{}", host.user, host.address));

    for arg in extra {
        args.push(arg.to_string());
    }

    args
}

/// Checks whether OpenSSH stderr indicates an authentication failure (wrong/rejected
/// credentials) as opposed to some other failure (host unreachable, remote command/file
/// missing, etc). Callers that retry across multiple targets (e.g. kubeconfig fetch's
/// candidate-path loop) should stop on this rather than keep retrying: each retry is another
/// failed login, and modern OpenSSH (`PerSourcePenalties`) or fail2ban-style tooling can
/// temporarily or permanently block the client after a handful of failures in a row.
///
/// A real OpenSSH login rejection always has the shape `<user>@<host>: Permission denied
/// (<methods>).`, where `<methods>` is the parenthesized list of auth methods that were tried
/// (e.g. `publickey`, `password`, `publickey,password`). That trailing `(...)` is what
/// distinguishes an actual auth failure from a *remote command's own* "Permission denied" (e.g.
/// `cat: /etc/kubernetes/admin.conf: Permission denied` when reading a root-owned file as a
/// non-root user), which never includes it (Issue #31: the bare substring match wrongly
/// classified that case as an SSH auth failure and aborted the candidate-path loop early).
pub fn is_auth_failure_error(stderr: &str) -> bool {
    stderr.contains("Permission denied (")
}

/// Checks whether OpenSSH stderr indicates that the remote host key has changed
/// (the classic "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!" error,
/// common when frequently recreated VMs reuse IPs).
pub fn is_host_key_changed_error(stderr: &str) -> bool {
    stderr.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
        || (stderr.contains("Host key for ") && stderr.contains("has changed"))
        || (stderr.contains("Host key verification failed") && stderr.contains("Offending"))
}

/// Parses the offending known_hosts file path from OpenSSH error output if present,
/// e.g. "Offending ED25519 key in /Users/m/.ssh/known_hosts:2" -> "/Users/m/.ssh/known_hosts".
pub fn extract_offending_known_hosts_file(stderr: &str) -> Option<String> {
    for line in stderr.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("Offending ") && trimmed.contains(" key in ") {
            if let Some(pos) = trimmed.find(" key in ") {
                let rest = &trimmed[pos + " key in ".len()..];
                if let Some(colon_pos) = rest.rfind(':') {
                    let path = rest[..colon_pos].trim();
                    if is_safe_known_hosts_path(path) {
                        return Some(path.to_string());
                    }
                }
            }
        }
        if trimmed.starts_with("Add correct host key in ") && trimmed.contains(" to get rid of") {
            let after = &trimmed["Add correct host key in ".len()..];
            if let Some(end_pos) = after.find(" to get rid of") {
                let path = after[..end_pos].trim();
                if is_safe_known_hosts_path(path) {
                    return Some(path.to_string());
                }
            }
        }
    }
    None
}

/// OpenSSH records non-22 ports only as `[addr]:port`, so the bare address is never the
/// offending entry for them; pruning it would delete the user's unrelated port-22 key.
fn known_hosts_name(address: &str, port: u16) -> String {
    if port == 22 {
        address.to_string()
    } else {
        format!("[{address}]:{port}")
    }
}

/// Prunes stale host keys using `ssh-keygen -R` for the given host and bastion (if applicable).
/// Invokes `ssh-keygen -f <offending_file> -R <target>` if an offending file was identified,
/// as well as the default `ssh-keygen -R <target>`.
pub async fn prune_stale_host_keys(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
    stderr: &str,
) {
    let _guard = KNOWN_HOSTS_PRUNE_LOCK.lock().await;
    let offending_file = extract_offending_known_hosts_file(stderr);

    let mut targets = vec![known_hosts_name(&host.address, host.port)];
    if let Some(b) = bastion {
        targets.push(known_hosts_name(&b.address, b.port));
    }

    for target in targets {
        if let Some(file) = &offending_file {
            let _ = runner
                .run(
                    "ssh-keygen",
                    &[
                        "-f".to_string(),
                        file.clone(),
                        "-R".to_string(),
                        target.clone(),
                    ],
                )
                .await;
        }

        let _ = runner.run("ssh-keygen", &["-R".to_string(), target]).await;
    }
}

/// Which hop's key changed: OpenSSH names the bastion in its error when it is the jump host's.
fn changed_key_label(host: &Host, bastion: Option<&Bastion>, stderr: &str) -> String {
    match bastion {
        Some(b)
            if stderr.contains(&format!(
                "Host key for {} has changed",
                known_hosts_name(&b.address, b.port)
            )) =>
        {
            format!("bastion {}", b.name)
        }
        _ => host.name.clone(),
    }
}

/// Runs `bin` and, if it fails with a changed-host-key error, prunes the stale known_hosts entry
/// and retries exactly once. Recreated VMs frequently reuse addresses, so a changed host key is
/// an expected condition here, not an attack signal. Each attempt is bounded (W2A-D2) and a
/// hung handshake becomes `handshake_timeout_message`.
pub async fn run_with_host_key_retry(
    runner: &dyn CommandRunner,
    bin: &str,
    args: &[String],
    env: &[(String, String)],
    host: &Host,
    bastion: Option<&Bastion>,
) -> Result<CommandOutput, String> {
    let limit = if bastion.is_some() {
        BASTION_SSH_TIMEOUT
    } else {
        DIRECT_SSH_TIMEOUT
    };
    match run_attempts(runner, bin, args, env, host, bastion, limit).await {
        Err(e) if e == RUNNER_TIMEOUT_ERROR => {
            let home = std::env::var("HOME").unwrap_or_default();
            Err(runner_timeout_message(host, bastion, &home))
        }
        result => map_hung_output(result, host, bastion),
    }
}

async fn run_attempts(
    runner: &dyn CommandRunner,
    bin: &str,
    args: &[String],
    env: &[(String, String)],
    host: &Host,
    bastion: Option<&Bastion>,
    limit: std::time::Duration,
) -> Result<CommandOutput, String> {
    let mut output = run_once(runner, bin, args, env, limit).await;

    if let Ok(ref out) = output {
        if !out.success && is_host_key_changed_error(&out.stderr) {
            prune_stale_host_keys(runner, host, bastion, &out.stderr).await;
            let label = changed_key_label(host, bastion, &out.stderr);
            output = run_once(runner, bin, args, env, limit).await;
            // Re-trusted only if the retry got past key exchange (success, or a login reply).
            if matches!(&output, Ok(o) if o.success || is_auth_failure_error(&o.stderr)) {
                recreate::host_key_retrusted(&label);
            }
        }
    }

    output
}

pub async fn probe_key_auth(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
) -> ProbeResult {
    if !is_safe_ssh_identifier(&host.user)
        || !is_safe_ssh_identifier(&host.address)
        || bastion.is_some_and(|b| {
            !is_safe_ssh_identifier(&b.user) || !is_safe_ssh_identifier(&b.address)
        })
    {
        return ProbeResult {
            host: host.name.clone(),
            reachable: false,
            detail: "unsafe SSH identifier".to_string(),
        };
    }

    let args = build_ssh_target_args(host, bastion, &["true"]);
    let output = run_with_host_key_retry(runner, "ssh", &args, &[], host, bastion).await;

    match output {
        Ok(output) => ProbeResult {
            host: host.name.clone(),
            reachable: output.success,
            detail: if output.success {
                if output.stdout.is_empty() {
                    "SSH key auth succeeded".to_string()
                } else {
                    output.stdout
                }
            } else if !output.stderr.is_empty() {
                output.stderr
            } else {
                output.stdout
            },
        },
        Err(err) => ProbeResult {
            host: host.name.clone(),
            reachable: false,
            detail: err,
        },
    }
}

pub async fn probe_password_auth(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
    password: &str,
) -> ProbeResult {
    if !is_safe_ssh_identifier(&host.user)
        || !is_safe_ssh_identifier(&host.address)
        || bastion.is_some_and(|b| {
            !is_safe_ssh_identifier(&b.user) || !is_safe_ssh_identifier(&b.address)
        })
    {
        return ProbeResult {
            host: host.name.clone(),
            reachable: false,
            detail: "unsafe SSH identifier".to_string(),
        };
    }

    // Refuse rather than risk it: a jump hop without BatchMode whose own key auth fails would
    // drop into an interactive password prompt -- for the BASTION, not the target -- and
    // sshpass would answer it with the target's password, leaking that credential to the wrong
    // host. Password auth here is target-host-only.
    if bastion.is_some() {
        return ProbeResult {
            host: host.name.clone(),
            reachable: false,
            detail: "password auth is not supported through a bastion/ProxyJump; use key auth for this host or remove the bastion".to_string(),
        };
    }

    // No BatchMode=yes here: BatchMode disables the interactive password prompt that sshpass
    // answers via SSHPASS, so this probe must allow that prompt through.
    let mut args = vec!["-e".to_string(), "ssh".to_string()];
    push_connection_options(&mut args, host);
    push_password_auth_options(&mut args);

    args.push("--".to_string());
    args.push(format!("{}@{}", host.user, host.address));
    args.push("true".to_string());

    let output = run_with_host_key_retry_timed(
        runner,
        "sshpass",
        &args,
        &[("SSHPASS".to_string(), password.to_string())],
        host,
        bastion,
    )
    .await;

    match output {
        Ok((output, _)) => ProbeResult {
            host: host.name.clone(),
            reachable: output.success,
            // The remote command is `true`: success stdout is noise that may echo the password.
            detail: if output.success {
                "SSH password auth succeeded".to_string()
            } else if !output.stderr.is_empty() {
                output.stderr
            } else {
                output.stdout
            },
        },
        Err(err) => ProbeResult {
            host: host.name.clone(),
            reachable: false,
            detail: err,
        },
    }
}

/// Dispatches to `probe_key_auth` or `probe_password_auth` based on `host.auth` (Issue #26).
/// `password` is only consulted for `AuthMode::Password`; a missing password in that mode is
/// reported as unreachable rather than silently falling back to key auth.
pub async fn probe_auth(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
    password: Option<&str>,
) -> ProbeResult {
    match host.auth {
        AuthMode::Key => probe_key_auth(runner, host, bastion).await,
        AuthMode::Password => match password {
            Some(pwd) => probe_password_auth(runner, host, bastion, pwd).await,
            None => ProbeResult {
                host: host.name.clone(),
                reachable: false,
                detail: "password required for password-auth host".to_string(),
            },
        },
    }
}

pub async fn deploy_public_key(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
    password: &str,
) -> Result<(), String> {
    if !is_safe_ssh_identifier(&host.user)
        || !is_safe_ssh_identifier(&host.address)
        || bastion.is_some_and(|b| {
            !is_safe_ssh_identifier(&b.user) || !is_safe_ssh_identifier(&b.address)
        })
    {
        return Err("unsafe SSH identifier".to_string());
    }

    let mut args = vec!["-e".to_string(), "ssh-copy-id".to_string()];
    push_connection_options(&mut args, host);
    push_password_auth_options(&mut args);

    if let Some(b) = bastion {
        push_bastion_proxy_command(&mut args, b);
    }

    args.push("--".to_string());
    args.push(format!("{}@{}", host.user, host.address));

    let output = run_with_host_key_retry_timed(
        runner,
        "sshpass",
        &args,
        &[("SSHPASS".to_string(), password.to_string())],
        host,
        bastion,
    )
    .await?
    .0;

    if output.success {
        Ok(())
    } else {
        Err(if !output.stderr.is_empty() {
            output.stderr
        } else {
            output.stdout
        })
    }
}

/// W5a-D1: upper bound for the SSH stage of one host, retries and delays included. Reason: a dead
/// host used to cost `retries` handshake timeouts before Connect could report it. Cost: a VM that
/// needs longer to boot than this is reported unreachable. Escape hatch: Connect again, or raise it.
pub const SSH_STAGE_BUDGET: std::time::Duration = std::time::Duration::from_secs(30);

/// Through a bastion one attempt may take all of `BASTION_SSH_TIMEOUT` (30s, two handshakes), so
/// the stage gets twice that: one retry stays possible.
const BASTION_STAGE_BUDGET: std::time::Duration =
    std::time::Duration::from_secs(2 * BASTION_SSH_TIMEOUT.as_secs());

pub fn stage_budget(bastion: Option<&Bastion>) -> std::time::Duration {
    if bastion.is_some() {
        BASTION_STAGE_BUDGET
    } else {
        SSH_STAGE_BUDGET
    }
}

/// W5a-D2: attempts allowed once TCP itself gets no answer. A refused connection (VM booting) is
/// not one of these and keeps the profile's retry policy.
const MAX_UNREACHABLE_ATTEMPTS: u32 = 2;

fn is_unreachable_error(detail: &str) -> bool {
    let no_route = [
        "No route to host",
        "Host is down",
        "Network is unreachable",
        // The bastion's `-W` forward got no TCP answer from the target.
        "connect failed: Connection timed out",
    ]
    .iter()
    .any(|s| detail.contains(s));
    // `connect to host H port N: ...` is TCP itself. "Connection timed out during banner
    // exchange" has TCP connected (VM booting) and must not match.
    no_route
        || detail.split(" port ").skip(1).any(|rest| {
            let rest = rest.trim_start_matches(|c: char| c.is_ascii_digit());
            rest.starts_with(": Operation timed out") || rest.starts_with(": Connection timed out")
        })
}

const BUDGET_EXHAUSTED_PREFIX: &str = "SSH timed out: no answer within ";

fn budget_exhausted_message(budget: std::time::Duration) -> String {
    format!("{BUDGET_EXHAUSTED_PREFIX}{}s", budget.as_secs())
}

/// Whether nothing answered at all (dead or hung host), so a further SSH step is pointless.
pub fn is_no_answer_error(detail: &str) -> bool {
    is_unreachable_error(detail)
        || detail.contains("timed out during the handshake")
        || detail.starts_with(BUDGET_EXHAUSTED_PREFIX)
}

pub async fn probe_with_retry(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
    retries: u32,
    retry_delay: std::time::Duration,
    password: Option<&str>,
) -> ProbeResult {
    let attempts = std::cmp::max(1, retries);
    let mut last_result = ProbeResult {
        host: host.name.clone(),
        reachable: false,
        detail: "No probe attempted".to_string(),
    };

    let budget = stage_budget(bastion);
    let deadline = tokio::time::Instant::now() + budget;
    let mut unreachable = 0;

    for attempt in 1..=attempts {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let probe = probe_auth(runner, host, bastion, password);
        match tokio::time::timeout(remaining, probe).await {
            Ok(result) => last_result = result,
            Err(_) => {
                // An earlier attempt's error says more than the budget does.
                if attempt == 1 {
                    last_result.detail = budget_exhausted_message(budget);
                }
                break;
            }
        }
        if last_result.reachable {
            return last_result;
        }
        if is_unreachable_error(&last_result.detail) {
            unreachable += 1;
            if unreachable >= MAX_UNREACHABLE_ATTEMPTS {
                break;
            }
        }
        if attempt < attempts {
            if tokio::time::Instant::now() + retry_delay >= deadline {
                break;
            }
            tokio::time::sleep(retry_delay).await;
        }
    }

    last_result
}

pub async fn bootstrap_host(
    runner: &dyn CommandRunner,
    host: &Host,
    bastion: Option<&Bastion>,
    password: &str,
    retries: u32,
    retry_delay: std::time::Duration,
) -> BootstrapResult {
    match deploy_public_key(runner, host, bastion, password).await {
        Ok(_) => {
            // Post-deploy verification is always key auth: bootstrap_host's whole purpose is
            // deploying a public key, so the freshly-deployed key is what we're confirming here.
            let probe_res =
                probe_with_retry(runner, host, bastion, retries, retry_delay, None).await;
            BootstrapResult {
                host: host.name.clone(),
                key_deployed: true,
                verified: probe_res.reachable,
                detail: probe_res.detail,
            }
        }
        Err(err) => BootstrapResult {
            host: host.name.clone(),
            key_deployed: false,
            verified: false,
            detail: err,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::config::{AuthMode, Host};
    use crate::services::process::CommandOutput;
    use async_trait::async_trait;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct FakeRunner {
        // returns success on the Nth call (1-indexed), failure before that
        succeed_on_call: usize,
        calls: AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for FakeRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            let n = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: if n >= self.succeed_on_call {
                    String::new()
                } else {
                    "Permission denied".into()
                },
                success: n >= self.succeed_on_call,
            })
        }
    }

    fn host() -> Host {
        Host {
            name: "cka-m1".into(),
            address: "192.0.2.10".into(),
            port: 22,
            user: "root".into(),
            identity_file: None,
            auth: AuthMode::Key,
        }
    }

    #[tokio::test]
    async fn probe_key_auth_reports_reachable_on_success() {
        let runner = FakeRunner {
            succeed_on_call: 1,
            calls: AtomicUsize::new(0),
        };
        let result = probe_key_auth(&runner, &host(), None).await;
        assert!(result.reachable);
    }

    #[tokio::test]
    async fn probe_with_retry_succeeds_after_transient_failures() {
        let runner = FakeRunner {
            succeed_on_call: 3,
            calls: AtomicUsize::new(0),
        };
        let result = probe_with_retry(
            &runner,
            &host(),
            None,
            3,
            std::time::Duration::from_millis(1),
            None,
        )
        .await;
        assert!(result.reachable);
    }

    #[tokio::test]
    async fn probe_with_retry_gives_up_after_max_retries() {
        let runner = FakeRunner {
            succeed_on_call: 99,
            calls: AtomicUsize::new(0),
        };
        let result = probe_with_retry(
            &runner,
            &host(),
            None,
            2,
            std::time::Duration::from_millis(1),
            None,
        )
        .await;
        assert!(!result.reachable);
    }

    /// Every attempt fails with `stderr` after `delay`.
    struct FailingRunner {
        stderr: &'static str,
        delay: std::time::Duration,
        calls: AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for FailingRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            tokio::time::sleep(self.delay).await;
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: self.stderr.into(),
                success: false,
            })
        }
    }

    async fn probe_failing(stderr: &'static str, delay_secs: u64, retries: u32) -> (usize, u64) {
        let runner = FailingRunner {
            stderr,
            delay: std::time::Duration::from_secs(delay_secs),
            calls: AtomicUsize::new(0),
        };
        let start = tokio::time::Instant::now();
        let delay = std::time::Duration::from_secs(1);
        let result = probe_with_retry(&runner, &host(), None, retries, delay, None).await;
        assert!(!result.reachable);
        (
            runner.calls.load(Ordering::SeqCst),
            start.elapsed().as_secs(),
        )
    }

    #[tokio::test(start_paused = true)]
    async fn unreachable_host_is_retried_only_once() {
        for stderr in [
            "ssh: connect to host 192.0.2.10 port 22: Operation timed out",
            "ssh: connect to host 192.0.2.10 port 22: No route to host",
            "ssh: connect to host 192.0.2.10 port 22: Host is down",
        ] {
            assert_eq!(probe_failing(stderr, 5, 10).await, (2, 11), "{stderr}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn refused_connection_keeps_the_retry_policy_within_the_stage_budget() {
        let refused = "ssh: connect to host 192.0.2.10 port 22: Connection refused";
        assert_eq!(probe_failing(refused, 0, 5).await, (5, 4));
        let (_, elapsed) = probe_failing(refused, 0, 1000).await;
        assert!(elapsed <= SSH_STAGE_BUDGET.as_secs(), "{elapsed}");
    }

    #[test]
    fn no_answer_classification_of_ssh_stderr() {
        for stderr in [
            "ssh: connect to host 192.0.2.10 port 22: Operation timed out",
            "ssh: connect to host 192.0.2.10 port 2222: Connection timed out",
            // Bastion itself dead.
            "ssh: connect to host 198.51.100.1 port 22: Operation timed out\r\n\
             Connection closed by UNKNOWN port 65535",
            // Bastion up, target dead.
            "channel 0: open failed: connect failed: Connection timed out\r\n\
             stdio forwarding failed\r\nConnection closed by UNKNOWN port 65535",
            "channel 0: open failed: connect failed: No route to host\r\n\
             stdio forwarding failed",
        ] {
            assert!(is_no_answer_error(stderr), "{stderr}");
        }
        for stderr in [
            "Connection timed out during banner exchange",
            "Connection timed out during banner exchange\r\n\
             Connection to 192.0.2.10 port 22 timed out",
            // Bastion up, target booting.
            "channel 0: open failed: connect failed: Connection refused\r\n\
             stdio forwarding failed\r\nConnection closed by UNKNOWN port 65535",
            "ssh: connect to host 192.0.2.10 port 22: Connection refused",
            "u@192.0.2.10: Permission denied (publickey).",
        ] {
            assert!(!is_no_answer_error(stderr), "{stderr}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn password_probe_banner_timeout_keeps_the_retry_policy() {
        let runner = FailingRunner {
            stderr: "Connection timed out during banner exchange",
            delay: std::time::Duration::ZERO,
            calls: AtomicUsize::new(0),
        };
        let mut host = host();
        host.auth = AuthMode::Password;
        let delay = std::time::Duration::from_secs(1);
        let result = probe_with_retry(&runner, &host, None, 4, delay, Some("pw")).await;
        assert!(!result.reachable);
        assert_eq!(runner.calls.load(Ordering::SeqCst), 4);
    }

    #[tokio::test(start_paused = true)]
    async fn bastion_stage_budget_leaves_room_for_one_retry() {
        let runner = FailingRunner {
            stderr: "",
            delay: std::time::Duration::from_secs(3600),
            calls: AtomicUsize::new(0),
        };
        let bastion = Bastion {
            name: "b".into(),
            address: "198.51.100.1".into(),
            port: 22,
            user: "u".into(),
            identity_file: None,
        };
        let start = tokio::time::Instant::now();
        let delay = std::time::Duration::from_secs(1);
        let result = probe_with_retry(&runner, &host(), Some(&bastion), 10, delay, None).await;
        assert_eq!(runner.calls.load(Ordering::SeqCst), 2);
        assert_eq!(start.elapsed().as_secs(), 60);
        assert!(is_no_answer_error(&result.detail), "{}", result.detail);
    }

    #[test]
    fn build_ssh_target_args_accepts_new_host_keys_without_prompting() {
        // Regression: without this, BatchMode connections to a host never seen
        // before (ClusterDeck's whole reason to exist -- frequently recreated
        // VMs) fail outright with "Host key verification failed." instead of
        // trust-on-first-use, because SSH's default StrictHostKeyChecking=ask
        // cannot prompt in BatchMode.
        let args = build_ssh_target_args(&host(), None, &[]);
        let pos = args
            .iter()
            .position(|a| a == "StrictHostKeyChecking=accept-new");
        assert!(
            pos.is_some(),
            "expected StrictHostKeyChecking=accept-new in ssh args"
        );
    }

    #[tokio::test]
    async fn build_ssh_target_args_includes_proxy_jump_when_bastion_present() {
        use crate::services::config::Bastion;
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        };
        let args = build_ssh_target_args(&host(), Some(&bastion), &[]);
        assert!(!args.iter().any(|a| a == "-J"));
        let proxy = args
            .iter()
            .find(|a| a.starts_with("ProxyCommand="))
            .expect("bastion hop must be a ProxyCommand");
        assert!(proxy.contains("-W '[%h]:%p'"));
        assert!(proxy.contains("BatchMode=yes"));
        assert!(proxy.contains("StrictHostKeyChecking=accept-new"));
        assert!(proxy.ends_with("-- 'ubuntu@10.0.0.10'"));
        assert!(!proxy.contains(" -i "));
        assert!(!proxy.contains("IdentitiesOnly"));

        let mut empty_identity = bastion.clone();
        empty_identity.identity_file = Some(String::new());
        let args = build_ssh_target_args(&host(), Some(&empty_identity), &[]);
        assert!(!args.iter().any(|a| a.contains(" -i ")));
    }

    #[test]
    fn bastion_proxy_command_carries_the_bastions_own_identity_file() {
        // Regression: `-J` never forwarded the bastion's identity_file to the jump hop, so a
        // bastion reachable only with that key failed with "Permission denied (publickey)".
        use crate::services::config::Bastion;
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 2222,
            user: "ubuntu".into(),
            identity_file: Some("~/keys/bastion key.pem".into()),
        };
        let args = build_ssh_target_args(&host(), Some(&bastion), &[]);
        let proxy = args
            .iter()
            .find(|a| a.starts_with("ProxyCommand="))
            .unwrap();
        assert!(proxy.contains("-p 2222"));
        assert!(proxy.contains("-o IdentitiesOnly=yes -i '~/keys/bastion key.pem'"));
    }

    #[test]
    fn bastion_proxy_command_quotes_shell_metacharacters_and_percent_tokens() {
        // ProxyCommand goes through `%` expansion and then `/bin/sh -c`; is_safe_ssh_identifier
        // still allows `;`, `$`, quotes and `%`, so those must arrive as literal text.
        use crate::services::config::Bastion;
        let bastion = Bastion {
            name: "b".into(),
            address: "h;touch /tmp/x".into(),
            port: 22,
            user: "o'k%h".into(),
            identity_file: Some("/k/$(id)".into()),
        };
        let mut args = Vec::new();
        push_bastion_proxy_command(&mut args, &bastion);
        assert_eq!(
            args[1],
            r"ProxyCommand=ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -p 22 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o ConnectionAttempts=1 -o IdentitiesOnly=yes -i '/k/$(id)' -W '[%h]:%p' -- 'o'\''k%%h@h;touch /tmp/x'"
        );
    }

    #[test]
    fn rejects_ssh_identifier_starting_with_dash() {
        assert!(!is_safe_ssh_identifier("-oProxyCommand=evil"));
        assert!(is_safe_ssh_identifier("root"));
    }

    #[tokio::test]
    async fn probe_key_auth_refuses_unsafe_user() {
        let runner = FakeRunner {
            succeed_on_call: 1,
            calls: AtomicUsize::new(0),
        };
        let mut h = host();
        h.user = "-oProxyCommand=evil".into();
        let result = probe_key_auth(&runner, &h, None).await;
        assert!(!result.reachable);
    }

    #[allow(clippy::type_complexity)]
    struct EnvCapturingRunner {
        calls: std::sync::Mutex<Vec<(Vec<String>, Vec<(String, String)>)>>,
    }

    #[async_trait]
    impl CommandRunner for EnvCapturingRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            })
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
                .push((args.to_vec(), env.to_vec()));
            self.run(bin, args).await
        }
    }

    #[tokio::test]
    async fn probe_password_auth_and_deploy_key_pass_password_via_env_not_argv() {
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let secret = "super_secret_password_123";

        let _ = probe_password_auth(&runner, &host(), None, secret).await;
        let _ = deploy_public_key(&runner, &host(), None, secret).await;

        let calls = runner.calls.lock().unwrap();
        assert_eq!(calls.len(), 2);
        for (args, env) in calls.iter() {
            assert!(args.contains(&"-e".to_string()));
            assert!(!args.contains(&secret.to_string()));
            assert!(env.contains(&("SSHPASS".to_string(), secret.to_string())));
        }
    }

    #[tokio::test]
    async fn deploy_public_key_routes_through_bastion_proxy_command() {
        use crate::services::config::Bastion;
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: Some("/k/bastion".into()),
        };
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let _ = deploy_public_key(&runner, &host(), Some(&bastion), "irrelevant").await;
        let calls = runner.calls.lock().unwrap();
        let args = &calls[0].0;
        assert!(!args.iter().any(|a| a.starts_with("ProxyJump=")));
        assert!(args
            .iter()
            .any(|a| a.starts_with("ProxyCommand=") && a.contains("-i '/k/bastion'")));
    }

    #[tokio::test]
    async fn shared_connection_options_present_on_all_three_ssh_argv_paths() {
        // Guards push_connection_options: a future SSH call site that forgets to route through
        // it (or that drops StrictHostKeyChecking/ConnectTimeout from it) fails this test, the
        // same class of regression AGENTS.md documents for probe_key_auth.
        let build_args = build_ssh_target_args(&host(), None, &[]);
        assert!(build_args.contains(&"StrictHostKeyChecking=accept-new".to_string()));
        assert!(build_args.contains(&"ConnectTimeout=5".to_string()));

        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let _ = probe_password_auth(&runner, &host(), None, "irrelevant").await;
        let _ = deploy_public_key(&runner, &host(), None, "irrelevant").await;

        let calls = runner.calls.lock().unwrap();
        assert_eq!(calls.len(), 2);
        for (args, _env) in calls.iter() {
            assert!(args.contains(&"StrictHostKeyChecking=accept-new".to_string()));
            assert!(args.contains(&"ConnectTimeout=5".to_string()));
        }
    }

    #[tokio::test]
    async fn password_auth_options_force_password_only_auth_on_every_sshpass_invocation() {
        // Regression: without these options, ssh tries a configured/default identity file
        // first; if that key is passphrase-protected, its "Enter passphrase" prompt has nothing
        // to answer it (sshpass only answers a *password* prompt) and the process hangs forever.
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let _ = probe_password_auth(&runner, &host(), None, "irrelevant").await;
        let _ = deploy_public_key(&runner, &host(), None, "irrelevant").await;

        let calls = runner.calls.lock().unwrap();
        assert_eq!(calls.len(), 2);
        for (args, _env) in calls.iter() {
            assert!(args.contains(&"PubkeyAuthentication=no".to_string()));
            assert!(args
                .contains(&"PreferredAuthentications=password,keyboard-interactive".to_string()));
            assert!(args.contains(&"NumberOfPasswordPrompts=1".to_string()));
        }
    }

    #[tokio::test]
    async fn probe_password_auth_refuses_bastion_without_touching_the_runner() {
        // A bastion hop built without BatchMode would fall back to an interactive prompt if its
        // own key auth failed, and sshpass would answer that prompt with the TARGET's password
        // -- leaking it to the bastion instead. Refuse the combination outright.
        use crate::services::config::Bastion;
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        };
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let result = probe_password_auth(&runner, &host(), Some(&bastion), "irrelevant").await;

        assert!(!result.reachable);
        assert!(result.detail.contains("bastion"));
        assert_eq!(runner.calls.lock().unwrap().len(), 0);
    }

    #[tokio::test]
    async fn probe_auth_refuses_bastion_for_password_hosts() {
        use crate::services::config::Bastion;
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        };
        let mut h = host();
        h.auth = AuthMode::Password;
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let result = probe_auth(&runner, &h, Some(&bastion), Some("irrelevant")).await;

        assert!(!result.reachable);
        assert!(result.detail.contains("bastion"));
        assert_eq!(runner.calls.lock().unwrap().len(), 0);
    }

    struct HangingRunner;

    #[async_trait]
    impl CommandRunner for HangingRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            std::future::pending::<()>().await;
            unreachable!("pending future never resolves");
        }

        async fn run_with_env(
            &self,
            _bin: &str,
            _args: &[String],
            _env: &[(String, String)],
        ) -> Result<CommandOutput, String> {
            std::future::pending::<()>().await;
            unreachable!("pending future never resolves");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn password_probe_times_out_instead_of_hanging_forever() {
        // Simulates the exact hang risk this hardening defends against: a runner whose child
        // process never returns (e.g. stuck on a prompt sshpass can't answer). With virtual time
        // paused, this resolves instantly instead of taking the real 30s bound, but still proves
        // the timeout fires rather than blocking connect_profile's join_all forever.
        let result = probe_password_auth(&HangingRunner, &host(), None, "irrelevant").await;
        assert!(!result.reachable);
        assert!(result.detail.contains("timed out"));
    }

    #[tokio::test]
    async fn probe_auth_dispatches_key_hosts_to_key_auth_without_touching_env_runner() {
        // Key mode (the default/unchanged path) must never go through run_with_env: no
        // password exists to carry, so it should behave exactly like probe_key_auth.
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let result = probe_auth(&runner, &host(), None, None).await;
        assert!(result.reachable);
        assert_eq!(runner.calls.lock().unwrap().len(), 0);
    }

    #[tokio::test]
    async fn probe_auth_dispatches_password_hosts_to_sshpass_with_no_batchmode() {
        let mut h = host();
        h.auth = AuthMode::Password;
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let secret = "super_secret_password_123";
        let result = probe_auth(&runner, &h, None, Some(secret)).await;
        assert!(result.reachable);

        let calls = runner.calls.lock().unwrap();
        assert_eq!(calls.len(), 1);
        let (args, env) = &calls[0];
        // BatchMode=yes would block the interactive password prompt sshpass answers, so the
        // password-mode argv must never include it (see push_connection_options's doc comment).
        assert!(!args.contains(&"BatchMode=yes".to_string()));
        assert!(args.contains(&"StrictHostKeyChecking=accept-new".to_string()));
        assert!(args.contains(&"-e".to_string()));
        assert!(!args.contains(&secret.to_string()));
        assert!(env.contains(&("SSHPASS".to_string(), secret.to_string())));
    }

    #[tokio::test]
    async fn probe_auth_reports_password_hosts_unreachable_without_a_password() {
        let mut h = host();
        h.auth = AuthMode::Password;
        let runner = EnvCapturingRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };
        let result = probe_auth(&runner, &h, None, None).await;
        assert!(!result.reachable);
        assert!(result.detail.contains("password"));
        // No process should be spawned when there is nothing to authenticate with.
        assert_eq!(runner.calls.lock().unwrap().len(), 0);
    }

    #[test]
    fn host_deserializes_default_auth_mode_as_key_for_legacy_yaml_without_the_field() {
        // Regression: profile YAML persisted before Issue #26 has no `auth` field at all.
        // #[serde(default)] on Host::auth must make that deserialize as Key, not fail.
        let legacy_yaml =
            "name: cka-m1\naddress: 192.0.2.10\nport: 22\nuser: root\nidentity_file: null\n";
        let parsed: Host = serde_yaml::from_str(legacy_yaml).expect("legacy host YAML must parse");
        assert_eq!(parsed.auth, AuthMode::Key);
    }

    #[test]
    fn host_round_trips_password_auth_mode_through_yaml() {
        let mut h = host();
        h.auth = AuthMode::Password;
        let yaml = serde_yaml::to_string(&h).unwrap();
        assert!(yaml.contains("auth: password"));
        let parsed: Host = serde_yaml::from_str(&yaml).unwrap();
        assert_eq!(parsed.auth, AuthMode::Password);
    }

    /// Real-process regression: FakeRunner tests above only prove build_ssh_target_args
    /// returns the right Vec<String>, not that a real spawned process actually receives
    /// those exact argv strings intact (shell/exec quoting, arg splitting, etc. can differ
    /// from a mocked call). Spawns a real OS process (a stub `ssh` script, since
    /// CommandRunner::run's resolve_cli_path only searches fixed system dirs and we must
    /// not shadow the real /usr/bin/ssh) via the same tokio::process::Command mechanism
    /// SystemRunner uses, and reads back the argv the OS actually delivered.
    /// AGENTS.md: this class of bug (missing StrictHostKeyChecking on probe_key_auth) was
    /// only caught by a real end-to-end SSH test, not FakeRunner unit tests.
    #[tokio::test]
    #[ignore = "spawns a real OS process; run manually with `cargo test -- --ignored`"]
    async fn real_process_receives_batchmode_stricthostkeychecking_and_proxycommand_argv() {
        use crate::services::config::Bastion;
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "clusterdeck-real-ssh-argv-test-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let capture_path = dir.join("captured_argv.txt");
        let stub_path = dir.join("ssh");
        std::fs::write(
            &stub_path,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > {}\n",
                capture_path.display()
            ),
        )
        .unwrap();
        let mut perms = std::fs::metadata(&stub_path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&stub_path, perms).unwrap();

        let bastion = Bastion {
            name: "bastion01".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        };
        let args = build_ssh_target_args(&host(), Some(&bastion), &["true"]);

        let output = tokio::process::Command::new(&stub_path)
            .args(&args)
            .output()
            .await
            .expect("failed to spawn stub ssh");
        assert!(output.status.success());

        let captured = std::fs::read_to_string(&capture_path).unwrap();
        assert!(
            captured.contains("BatchMode=yes"),
            "missing BatchMode=yes in real argv: {captured}"
        );
        assert!(
            captured.contains("StrictHostKeyChecking=accept-new"),
            "missing StrictHostKeyChecking=accept-new in real argv: {captured}"
        );
        assert!(
            captured.contains("ProxyCommand=ssh ") && captured.contains("-W '[%h]:%p'"),
            "missing bastion ProxyCommand in real argv: {captured}"
        );
        assert!(
            captured.contains("'ubuntu@10.0.0.10'"),
            "missing bastion target in real argv: {captured}"
        );
        assert!(
            captured.contains(&format!("{}@{}", host().user, host().address)),
            "missing target host in real argv: {captured}"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn pruned_key_is_reported_to_the_tracking_scope() {
        let runner = HostKeyPruningTestRunner {
            calls: Default::default(),
        };
        let h = host();
        let (result, labels) = recreate::track_host_keys(probe_key_auth(&runner, &h, None)).await;
        assert!(result.reachable);
        assert_eq!(labels, std::slice::from_ref(&h.name));
    }

    /// First `ssh` reports a changed key; the retry times out.
    struct RetryTimesOutRunner {
        ssh_calls: std::sync::atomic::AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for RetryTimesOutRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            use std::sync::atomic::Ordering;
            if bin == "ssh" && self.ssh_calls.fetch_add(1, Ordering::SeqCst) > 0 {
                return Err(RUNNER_TIMEOUT_ERROR.to_string());
            }
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: if bin == "ssh" {
                    "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nOffending ED25519 key in /Users/m/.ssh/known_hosts:2\nHost key verification failed.".into()
                } else {
                    String::new()
                },
                success: bin != "ssh",
            })
        }
    }

    #[tokio::test]
    async fn pruned_key_is_not_reported_when_the_retry_times_out() {
        let runner = RetryTimesOutRunner {
            ssh_calls: Default::default(),
        };
        let h = host();
        let (result, labels) = recreate::track_host_keys(probe_key_auth(&runner, &h, None)).await;
        assert!(!result.reachable);
        assert_eq!(runner.ssh_calls.into_inner(), 2);
        assert!(labels.is_empty());
    }

    #[test]
    fn changed_key_label_names_the_hop_whose_key_changed() {
        let h = host();
        let b = Bastion {
            name: "jump".into(),
            address: "198.51.100.1".into(),
            port: 2222,
            user: "u".into(),
            identity_file: None,
        };
        let jump = "Host key for [198.51.100.1]:2222 has changed";
        assert_eq!(changed_key_label(&h, Some(&b), jump), "bastion jump");
        assert_eq!(changed_key_label(&h, Some(&b), "other"), h.name);
    }

    #[test]
    fn is_host_key_changed_error_detects_all_patterns() {
        let actual_error = r#"
@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @
@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!
Someone could be eavesdropping on you right now (man-in-the-middle attack)!
It is also possible that a host key has just been changed.
The fingerprint for the ED25519 key sent by the remote host is SHA256:VuSZc8Rg1PGTVRvt6IzIShJ0C0ssgZZrFQMVDeMkXns.
Please contact your system administrator.
Add correct host key in /Users/m/.ssh/known_hosts to get rid of this message.
Offending ED25519 key in /Users/m/.ssh/known_hosts:2
Host key for 172.16.221.136 has changed and you have requested strict checking.
Host key verification failed.
"#;
        assert!(is_host_key_changed_error(actual_error));
        assert!(is_host_key_changed_error(
            "Host key for 10.0.0.1 has changed"
        ));
        assert!(!is_host_key_changed_error("Permission denied (publickey)"));
        assert!(!is_host_key_changed_error("Connection timed out"));
    }

    #[test]
    fn extract_offending_known_hosts_file_extracts_path() {
        let stderr1 =
            "Offending ED25519 key in /Users/m/.ssh/known_hosts:2\nHost key verification failed.";
        assert_eq!(
            extract_offending_known_hosts_file(stderr1),
            Some("/Users/m/.ssh/known_hosts".to_string())
        );

        let stderr2 = "Add correct host key in /custom/hosts to get rid of this message.";
        assert_eq!(
            extract_offending_known_hosts_file(stderr2),
            Some("/custom/hosts".to_string())
        );

        let stderr3 = "Permission denied (publickey)";
        assert_eq!(extract_offending_known_hosts_file(stderr3), None);
    }

    struct HostKeyPruningTestRunner {
        calls: std::sync::Mutex<Vec<(String, Vec<String>)>>,
    }

    #[async_trait]
    impl CommandRunner for HostKeyPruningTestRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            let mut calls = self.calls.lock().unwrap();
            calls.push((bin.to_string(), args.to_vec()));
            let call_count = calls.len();
            drop(calls);

            if bin == "ssh" && call_count == 1 {
                Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nOffending ED25519 key in /Users/m/.ssh/known_hosts:2\nHost key verification failed.".into(),
                    success: false,
                })
            } else if bin == "ssh-keygen" {
                Ok(CommandOutput {
                    stdout: "# Host found and updated".into(),
                    stderr: String::new(),
                    success: true,
                })
            } else if bin == "ssh" {
                Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: String::new(),
                    success: true,
                })
            } else {
                Err(format!("unexpected bin: {bin}"))
            }
        }
    }

    #[tokio::test]
    async fn probe_key_auth_auto_prunes_stale_host_key_and_retries_successfully() {
        let runner = HostKeyPruningTestRunner {
            calls: std::sync::Mutex::new(Vec::new()),
        };

        let result = probe_key_auth(&runner, &host(), None).await;
        assert!(result.reachable);
        assert_eq!(result.detail, "SSH key auth succeeded");

        let recorded = runner.calls.lock().unwrap();
        // Call 1: ssh (failed with host key mismatch)
        assert_eq!(recorded[0].0, "ssh");
        // Call 2: ssh-keygen -f /Users/m/.ssh/known_hosts -R 192.0.2.10
        assert_eq!(recorded[1].0, "ssh-keygen");
        assert_eq!(
            recorded[1].1,
            vec![
                "-f".to_string(),
                "/Users/m/.ssh/known_hosts".to_string(),
                "-R".to_string(),
                "192.0.2.10".to_string(),
            ]
        );
        // Call 3: ssh-keygen -R 192.0.2.10 (default known_hosts)
        assert_eq!(recorded[2].0, "ssh-keygen");
        assert_eq!(
            recorded[2].1,
            vec!["-R".to_string(), "192.0.2.10".to_string()]
        );
        // Call 4: ssh retry (succeeded)
        assert_eq!(recorded[3].0, "ssh");
    }

    struct ConcurrencyProbeRunner {
        in_flight: std::sync::atomic::AtomicUsize,
        max_in_flight: std::sync::atomic::AtomicUsize,
        keygen_args: std::sync::Mutex<Vec<Vec<String>>>,
    }

    #[async_trait]
    impl CommandRunner for ConcurrencyProbeRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            use std::sync::atomic::Ordering::SeqCst;
            assert_eq!(bin, "ssh-keygen");
            let now = self.in_flight.fetch_add(1, SeqCst) + 1;
            self.max_in_flight.fetch_max(now, SeqCst);
            self.keygen_args.lock().unwrap().push(args.to_vec());
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            self.in_flight.fetch_sub(1, SeqCst);
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    #[tokio::test]
    async fn concurrent_prunes_never_run_ssh_keygen_in_parallel() {
        use std::sync::atomic::Ordering::SeqCst;
        let runner = ConcurrencyProbeRunner {
            in_flight: Default::default(),
            max_in_flight: Default::default(),
            keygen_args: std::sync::Mutex::new(Vec::new()),
        };
        let hosts: Vec<Host> = ["192.0.2.11", "192.0.2.12", "192.0.2.13"]
            .iter()
            .map(|a| {
                let mut h = host();
                h.address = a.to_string();
                h
            })
            .collect();

        futures::future::join_all(
            hosts
                .iter()
                .map(|h| prune_stale_host_keys(&runner, h, None, "")),
        )
        .await;

        assert_eq!(runner.max_in_flight.load(SeqCst), 1);
        let calls = runner.keygen_args.lock().unwrap();
        assert_eq!(calls.len(), 3);
        for h in &hosts {
            assert!(calls.contains(&vec!["-R".to_string(), h.address.clone()]));
        }
    }

    #[tokio::test]
    async fn prune_uses_bracketed_form_only_for_non_default_ports() {
        let runner = ConcurrencyProbeRunner {
            in_flight: Default::default(),
            max_in_flight: Default::default(),
            keygen_args: std::sync::Mutex::new(Vec::new()),
        };
        let mut h = host();
        h.address = "127.0.0.1".to_string();
        h.port = 2250;
        prune_stale_host_keys(&runner, &h, None, "").await;
        h.port = 22;
        prune_stale_host_keys(&runner, &h, None, "").await;

        let calls = runner.keygen_args.lock().unwrap();
        assert_eq!(
            *calls,
            vec![
                vec!["-R".to_string(), "[127.0.0.1]:2250".to_string()],
                vec!["-R".to_string(), "127.0.0.1".to_string()],
            ]
        );
    }

    #[test]
    fn is_auth_failure_error_matches_real_openssh_login_rejections() {
        assert!(is_auth_failure_error(
            "root@192.0.2.10: Permission denied (publickey,password)."
        ));
        assert!(is_auth_failure_error(
            "ubuntu@192.0.2.10: Permission denied (publickey)."
        ));
    }

    #[test]
    fn is_auth_failure_error_ignores_remote_command_permission_errors() {
        // Issue #31: a remote `cat` failing on a root-owned file prints "Permission denied"
        // too, but never with the parenthesized auth-methods suffix -- this must NOT be
        // classified as an SSH login failure, or the kubeconfig candidate-path loop aborts
        // after the first unreadable path instead of trying the rest.
        assert!(!is_auth_failure_error(
            "cat: /etc/kubernetes/admin.conf: Permission denied"
        ));
        assert!(!is_auth_failure_error(
            "sudo: cat: /etc/kubernetes/admin.conf: Permission denied"
        ));
    }

    #[test]
    fn batch_mode_argv_carries_keepalive_and_host_key_options_on_both_hops() {
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        };
        let args = build_ssh_target_args(&host(), Some(&bastion), &["true"]);
        let proxy = args
            .iter()
            .find(|a| a.starts_with("ProxyCommand="))
            .unwrap();
        for option in [
            "BatchMode=yes",
            "StrictHostKeyChecking=accept-new",
            "ServerAliveInterval=5",
            "ServerAliveCountMax=2",
            "ConnectionAttempts=1",
        ] {
            assert!(args.contains(&option.to_string()), "{option}: {args:?}");
            assert!(proxy.contains(option), "{option}: {proxy}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn key_probe_against_a_hung_vm_fails_within_the_bound() {
        let started = tokio::time::Instant::now();
        let result = probe_key_auth(&HangingRunner, &host(), None).await;
        assert!(!result.reachable);
        assert_eq!(result.detail, handshake_timeout_message(&host(), None));
        assert_eq!(started.elapsed(), DIRECT_SSH_TIMEOUT);
    }

    #[test]
    fn tcc_protected_folder_matches_only_the_top_level_protected_folders() {
        let home = "/Users/dev";
        assert_eq!(
            tcc_protected_folder("/Users/dev/Documents/vm/.vagrant/key", home),
            Some("Documents")
        );
        assert_eq!(tcc_protected_folder("~/Desktop/key", home), Some("Desktop"));
        assert_eq!(
            tcc_protected_folder("~/Downloads/key", home),
            Some("Downloads")
        );
        assert_eq!(
            tcc_protected_folder("/Users/dev/.ssh/id_ed25519", home),
            None
        );
        assert_eq!(
            tcc_protected_folder("/Users/dev/src/Documents/key", home),
            None
        );
        assert_eq!(
            tcc_protected_folder("/Users/devx/Documents/key", home),
            None
        );
        assert_eq!(tcc_protected_folder("/opt/Documents/key", home), None);
        assert_eq!(
            tcc_protected_folder("~/Documents/key", ""),
            Some("Documents")
        );
        assert_eq!(tcc_protected_folder("/Documents/key", ""), None);
        assert_eq!(
            tcc_protected_folder("/Users/dev/Documents/key", "/Users/dev/"),
            Some("Documents")
        );
        assert_eq!(
            tcc_protected_folder("~//documents/key", home),
            Some("Documents")
        );
    }

    #[test]
    fn runner_timeout_with_a_key_in_documents_names_the_macos_permission() {
        let mut h = host();
        h.identity_file = Some("/Users/dev/Documents/vm/key".into());
        let message = runner_timeout_message(&h, None, "/Users/dev");
        assert!(message.contains("~/Documents"), "{message}");
        assert!(message.contains("Files & Folders"), "{message}");
        assert!(!message.contains("bastion"), "{message}");
        // Still a no-answer error, so Connect skips the remaining SSH stages as before.
        assert!(is_no_answer_error(&message), "{message}");
    }

    #[test]
    fn runner_timeout_checks_the_bastion_key_too() {
        let bastion = Bastion {
            name: "b".into(),
            address: "198.51.100.1".into(),
            port: 22,
            user: "u".into(),
            identity_file: Some("~/Desktop/jump".into()),
        };
        let message = runner_timeout_message(&host(), Some(&bastion), "/Users/dev");
        assert!(message.contains("~/Desktop"), "{message}");
        assert!(
            message.contains("or its bastion is unresponsive"),
            "{message}"
        );
    }

    #[test]
    fn runner_timeout_without_a_protected_key_keeps_the_hung_vm_message() {
        assert_eq!(
            runner_timeout_message(&host(), None, "/Users/dev"),
            handshake_timeout_message(&host(), None)
        );
    }

    #[tokio::test(start_paused = true)]
    async fn bastion_key_probe_gets_the_larger_bound() {
        let bastion = Bastion {
            name: "b".into(),
            address: "10.0.0.10".into(),
            port: 22,
            user: "ubuntu".into(),
            identity_file: None,
        };
        let started = tokio::time::Instant::now();
        let result = probe_key_auth(&HangingRunner, &host(), Some(&bastion)).await;
        assert!(result.detail.contains("bastion"), "{}", result.detail);
        assert_eq!(started.elapsed(), BASTION_SSH_TIMEOUT);
    }

    struct StderrRunner(&'static str);

    #[async_trait]
    impl CommandRunner for StderrRunner {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: self.0.to_string(),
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

    #[tokio::test]
    async fn banner_and_keepalive_stderr_map_to_the_hung_vm_message() {
        for stderr in [
            "Connection timed out during banner exchange",
            "Timeout, server 192.0.2.10 not responding.",
        ] {
            let result = probe_key_auth(&StderrRunner(stderr), &host(), None).await;
            assert_eq!(result.detail, handshake_timeout_message(&host(), None));
        }
        let down = "ssh: connect to host 192.0.2.10 port 22: Operation timed out";
        let result = probe_key_auth(&StderrRunner(down), &host(), None).await;
        assert_eq!(result.detail, down);
    }

    #[test]
    fn scrub_password_table() {
        // (password, success, stdout, stderr) -> (stdout, stderr)
        let cases = [
            (
                ("s3cret", false, "got s3cret", "bad s3cret"),
                ("got ***", "bad ***"),
            ),
            // Successful stdout is fetched content and is kept as is.
            (
                ("s3cret", true, "data s3cret", "warn s3cret"),
                ("data s3cret", "warn ***"),
            ),
            (
                ("", false, "out", "Permission denied"),
                ("out", "Permission denied"),
            ),
            (("d", false, "", "denied"), ("", "***enie***")),
        ];
        for ((secret, success, stdout, stderr), (want_out, want_err)) in cases {
            let output = CommandOutput {
                stdout: stdout.to_string(),
                stderr: stderr.to_string(),
                success,
            };
            let env = [("SSHPASS".to_string(), secret.to_string())];
            let got = scrub_password(output, &env);
            assert_eq!(got.stdout, want_out, "secret {secret:?}");
            assert_eq!(got.stderr, want_err, "secret {secret:?}");
        }
    }

    #[tokio::test]
    async fn short_password_is_scrubbed_but_still_classified_as_auth_failure() {
        let runner = StderrRunner("root@192.0.2.10: Permission denied (password).");
        for secret in ["d", "ie"] {
            let env = [("SSHPASS".to_string(), secret.to_string())];
            let (output, auth_failed) =
                run_with_host_key_retry_timed(&runner, "sshpass", &[], &env, &host(), None)
                    .await
                    .unwrap();
            assert!(auth_failed, "secret {secret:?}");
            assert!(!output.stderr.contains(secret), "secret {secret:?}");
        }
    }

    #[tokio::test]
    async fn probe_password_auth_success_detail_ignores_stdout() {
        struct EchoingRunner;

        #[async_trait]
        impl CommandRunner for EchoingRunner {
            async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
                Ok(CommandOutput {
                    stdout: "your password is hunter2".to_string(),
                    stderr: String::new(),
                    success: true,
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

        let result = probe_password_auth(&EchoingRunner, &host(), None, "hunter2").await;
        assert!(result.reachable);
        assert_eq!(result.detail, "SSH password auth succeeded");
    }
}
