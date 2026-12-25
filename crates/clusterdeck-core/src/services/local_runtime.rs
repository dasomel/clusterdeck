#![allow(dead_code)]

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

use crate::services::local_runtime_lifecycle::LocalRuntimeProvider;
use crate::services::process::{CommandLimits, CommandRunner};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiscoveredLocalHost {
    pub provider: String,
    pub instance_name: String,
    pub status: String,
    pub host_name: String,
    pub address: String,
    pub port: u16,
    pub user: String,
    pub identity_file: Option<String>,
    pub runtime: Option<String>,
    pub kube_context: Option<String>,
    pub kube_remote_path: Option<String>,
    pub arch: Option<String>,
    pub cpus: Option<u32>,
    pub memory_bytes: Option<u64>,
    pub disk_bytes: Option<u64>,
    pub docker_context: Option<String>,
    #[serde(default)]
    pub volatile_forward: bool,
    /// Vagrant only: the project directory, persisted into `Profile.local_runtime` so the
    /// endpoint can be re-resolved at connect time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vagrant_project_dir: Option<String>,
}

/// Guest probe for the kubeconfig files a cluster install leaves behind.
const GUEST_KUBECONFIG_SCRIPT: &str = "test -f /etc/rancher/k3s/k3s.yaml && echo HAS_K3S; \
test -f /etc/rancher/rke2/rke2.yaml && echo HAS_RKE2; \
test -f /etc/kubernetes/admin.conf && echo HAS_KUBEADM; \
test -f /var/lib/k0s/pki/admin.conf && echo HAS_K0S; true";

fn found_kubeconfig(stdout: &str) -> Option<&'static str> {
    [
        ("HAS_K3S", "/etc/rancher/k3s/k3s.yaml"),
        ("HAS_RKE2", "/etc/rancher/rke2/rke2.yaml"),
        ("HAS_KUBEADM", "/etc/kubernetes/admin.conf"),
        ("HAS_K0S", "/var/lib/k0s/pki/admin.conf"),
    ]
    .into_iter()
    .find(|(marker, _)| stdout.lines().any(|l| l.trim() == *marker))
    .map(|(_, path)| path)
}

/// Bounded key-auth SSH command in a detected guest. `None` when a value is unsafe for argv, or
/// the command fails or times out.
async fn probe_guest(
    runner: &dyn CommandRunner,
    name: &str,
    address: &str,
    port: u16,
    user: &str,
    identity_file: Option<&str>,
    script: &str,
) -> Option<String> {
    let safe = crate::services::validate::is_safe_ssh_identifier;
    if !safe(address) || !safe(user) || identity_file.is_some_and(|k| !safe(k)) {
        return None;
    }
    // Throwaway Host: build_ssh_target_args only reads address/port/user/identity_file.
    let host = crate::services::config::Host {
        name: name.to_string(),
        address: address.to_string(),
        port,
        user: user.to_string(),
        identity_file: identity_file.map(str::to_string),
        auth: crate::services::config::AuthMode::Key,
    };
    let args = crate::services::ssh::build_ssh_target_args(&host, None, &[script]);
    runner
        .run_bounded("ssh", &args, CommandLimits::default())
        .await
        .ok()
        .filter(|o| o.success)
        .map(|o| o.stdout)
}

/// The kubeconfig file present in a guest, if the key-auth probe finds one. A changed host key
/// is pruned and retried; one time limit covers both attempts.
pub(crate) async fn guest_kubeconfig_path(
    runner: &dyn CommandRunner,
    host: &crate::services::config::Host,
) -> Option<&'static str> {
    let safe = crate::services::validate::is_safe_ssh_identifier;
    if !safe(&host.address)
        || !safe(&host.user)
        || host.identity_file.as_deref().is_some_and(|k| !safe(k))
    {
        return None;
    }
    let args = crate::services::ssh::build_ssh_target_args(host, None, &[GUEST_KUBECONFIG_SCRIPT]);
    let out = tokio::time::timeout(
        CommandLimits::default().timeout,
        crate::services::inventory::ssh_probe(runner, host, &args),
    )
    .await
    .ok()?
    .ok()
    .filter(|o| o.success)?;
    found_kubeconfig(&out.stdout)
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct SshConfigBlock {
    pub host: Option<String>,
    pub hostname: Option<String>,
    pub port: Option<u16>,
    pub user: Option<String>,
    pub identity_file: Option<String>,
}

pub fn parse_ssh_config_blocks(raw: &str) -> Vec<SshConfigBlock> {
    let mut blocks = Vec::new();
    let mut current: Option<SshConfigBlock> = None;

    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("Host ") {
            if let Some(b) = current.take() {
                blocks.push(b);
            }
            current = Some(SshConfigBlock {
                host: Some(rest.trim().to_string()),
                ..Default::default()
            });
            continue;
        }

        if let Some(ref mut b) = current {
            if let Some(rest) = trimmed.strip_prefix("Hostname ") {
                b.hostname = Some(rest.trim().trim_matches('"').to_string());
            } else if let Some(rest) = trimmed.strip_prefix("HostName ") {
                b.hostname = Some(rest.trim().trim_matches('"').to_string());
            } else if let Some(rest) = trimmed.strip_prefix("Port ") {
                if let Ok(p) = rest.trim().parse::<u16>() {
                    b.port = Some(p);
                }
            } else if let Some(rest) = trimmed.strip_prefix("User ") {
                b.user = Some(rest.trim().trim_matches('"').to_string());
            } else if let Some(rest) = trimmed.strip_prefix("IdentityFile ") {
                let candidate = rest.trim().trim_matches('"').to_string();
                if b.identity_file.is_none() {
                    b.identity_file = Some(candidate);
                } else if let Some(ref existing) = b.identity_file {
                    if !Path::new(existing).exists() && Path::new(&candidate).exists() {
                        b.identity_file = Some(candidate);
                    }
                }
            }
        }
    }

    if let Some(b) = current {
        blocks.push(b);
    }

    blocks
}

fn parse_ssh_config_block(raw: &str) -> SshConfigBlock {
    parse_ssh_config_blocks(raw)
        .into_iter()
        .next()
        .unwrap_or_default()
}

#[derive(Deserialize, Debug, Clone, PartialEq)]
pub struct ColimaListRow {
    pub name: String,
    pub status: Option<String>,
    pub runtime: Option<String>,
    pub arch: Option<String>,
    pub cpus: Option<u32>,
    pub memory: Option<u64>,
    pub disk: Option<u64>,
    #[serde(default)]
    pub address: Option<String>,
}

pub fn parse_colima_json_rows(text: &str) -> Result<Vec<ColimaListRow>, String> {
    let text = text.trim();
    if text.is_empty() {
        return Ok(Vec::new());
    }
    if text.starts_with('[') {
        serde_json::from_str(text).map_err(|e| format!("invalid Colima JSON: {e}"))
    } else {
        text.lines()
            .map(|line| serde_json::from_str(line).map_err(|e| format!("invalid Colima JSON: {e}")))
            .collect()
    }
}

#[derive(Deserialize)]
struct DockerContextRow {
    #[serde(rename = "Name")]
    name: String,
}

async fn detect_docker_contexts(runner: &dyn CommandRunner) -> HashSet<String> {
    let output = match runner
        .run_bounded(
            "docker",
            &[
                "context".into(),
                "ls".into(),
                "--format".into(),
                "json".into(),
            ],
            CommandLimits::default(),
        )
        .await
    {
        Ok(res) if res.success => res.stdout,
        _ => return HashSet::new(),
    };

    output
        .lines()
        .filter_map(|line| serde_json::from_str::<DockerContextRow>(line.trim()).ok())
        .map(|row| row.name)
        .collect()
}

async fn detect_colima(
    runner: &dyn CommandRunner,
    docker_contexts: &HashSet<String>,
    probe_kube: bool,
) -> Vec<DiscoveredLocalHost> {
    let mut out = Vec::new();
    let list_output = match runner
        .run_bounded(
            "colima",
            &["list".to_string(), "--json".to_string()],
            CommandLimits::default(),
        )
        .await
    {
        Ok(res) if res.success => res.stdout,
        _ => return out,
    };

    let entries = match parse_colima_json_rows(&list_output) {
        Ok(es) => es,
        Err(_) => list_output
            .lines()
            .filter_map(|l| {
                let l = l.trim();
                if l.is_empty() {
                    None
                } else {
                    serde_json::from_str(l).ok()
                }
            })
            .collect(),
    };

    for entry in entries {
        // entry.name is untrusted `colima list --json` output; a leading `-` would be parsed as
        // a CLI option.
        if !crate::services::validate::is_safe_ssh_identifier(&entry.name) {
            continue;
        }

        let status = entry.status.unwrap_or_else(|| "Unknown".to_string());
        let mut has_k8s = entry
            .runtime
            .as_deref()
            .map(|r| r.contains("k3s") || r.contains("kubernetes"))
            .unwrap_or(false);

        let mut ssh_args = vec!["ssh-config".to_string()];
        if entry.name != "default" {
            ssh_args.push("--profile".to_string());
            ssh_args.push(entry.name.clone());
        }

        let mut address = "127.0.0.1".to_string();
        let mut port = 22;
        let mut user = "root".to_string();
        let mut identity_file = None;

        if let Ok(ssh_res) = runner
            .run_bounded("colima", &ssh_args, CommandLimits::default())
            .await
        {
            if ssh_res.success {
                let parsed = parse_ssh_config_block(&ssh_res.stdout);
                if let Some(h) = parsed.hostname {
                    address = h;
                }
                if let Some(p) = parsed.port {
                    port = p;
                }
                if let Some(u) = parsed.user {
                    user = u;
                }
                identity_file = parsed.identity_file;
            }
        }

        // Issue #168: k3s installed inside the guest while Colima's own kubernetes is disabled
        // leaves no "k3s" in the runtime string, so probe the running guest for its kubeconfig.
        // Failure/timeout keeps the previous "no kubeconfig source" result.
        if probe_kube && !has_k8s && status == "Running" {
            has_k8s = probe_guest(
                runner,
                &entry.name,
                &address,
                port,
                &user,
                identity_file.as_deref(),
                "test -f /etc/rancher/k3s/k3s.yaml && echo HAS_K3S || true",
            )
            .await
            .is_some_and(|out| out.contains("HAS_K3S"));
        }

        let host_name = if entry.name == "default" {
            "colima-vm".to_string()
        } else {
            format!("colima-{}", entry.name)
        };

        let kube_context = if has_k8s {
            if entry.name == "default" {
                Some("colima".to_string())
            } else {
                Some(format!("colima-{}", entry.name))
            }
        } else {
            None
        };

        let kube_remote_path = if has_k8s {
            Some("/etc/rancher/k3s/k3s.yaml".to_string())
        } else {
            None
        };

        let docker_context = {
            let context = if entry.name == "default" {
                "colima".to_string()
            } else {
                format!("colima-{}", entry.name)
            };
            docker_contexts.contains(&context).then_some(context)
        };

        out.push(DiscoveredLocalHost {
            provider: "Colima".to_string(),
            instance_name: entry.name,
            status,
            host_name,
            address,
            port,
            user,
            identity_file,
            runtime: entry.runtime,
            kube_context,
            kube_remote_path,
            arch: entry.arch,
            cpus: entry.cpus,
            memory_bytes: entry.memory,
            disk_bytes: entry.disk,
            docker_context,
            volatile_forward: false,
            vagrant_project_dir: None,
        });
    }
    out
}

#[derive(Deserialize)]
struct LimaUser {
    name: Option<String>,
}

#[derive(Deserialize)]
struct LimaConfig {
    user: Option<LimaUser>,
}

#[derive(Deserialize)]
struct LimaListRow {
    name: String,
    status: Option<String>,
    #[serde(rename = "sshAddress")]
    ssh_address: Option<String>,
    #[serde(rename = "sshLocalPort")]
    ssh_local_port: Option<u16>,
    #[serde(rename = "IdentityFile")]
    identity_file: Option<String>,
    config: Option<LimaConfig>,
    arch: Option<String>,
    cpus: Option<u32>,
    memory: Option<u64>,
    disk: Option<u64>,
}

async fn detect_lima(runner: &dyn CommandRunner, probe_kube: bool) -> Vec<DiscoveredLocalHost> {
    let mut out = Vec::new();
    let list_output = match runner
        .run_bounded(
            "limactl",
            &["list".to_string(), "--json".to_string()],
            CommandLimits::default(),
        )
        .await
    {
        Ok(res) if res.success => res.stdout,
        _ => return out,
    };

    let rows = list_output
        .lines()
        .filter_map(|line| serde_json::from_str::<LimaListRow>(line.trim()).ok());
    let hosts = rows.map(|entry| async move {
        let status = entry.status.unwrap_or_else(|| "Unknown".to_string());
        let address = entry.ssh_address.unwrap_or_else(|| "127.0.0.1".to_string());
        let port = entry.ssh_local_port.unwrap_or(0);
        let user = entry
            .config
            .and_then(|c| c.user)
            .and_then(|u| u.name)
            .unwrap_or_else(|| "root".to_string());

        let host_name = format!("lima-{}", entry.name);

        let mut kube_remote_path = None;
        if probe_kube
            && status == "Running"
            && port != 0
            && crate::services::validate::is_safe_ssh_identifier(&entry.name)
        {
            kube_remote_path = probe_guest(
                runner,
                &entry.name,
                &address,
                port,
                &user,
                entry.identity_file.as_deref(),
                GUEST_KUBECONFIG_SCRIPT,
            )
            .await
            .and_then(|out| found_kubeconfig(&out));
        }
        let kube_context = kube_remote_path.map(|_| host_name.clone());

        DiscoveredLocalHost {
            provider: "Lima".to_string(),
            instance_name: entry.name,
            status,
            host_name,
            address,
            port,
            user,
            identity_file: entry.identity_file,
            runtime: None,
            kube_context,
            kube_remote_path: kube_remote_path.map(str::to_string),
            arch: entry.arch,
            cpus: entry.cpus,
            memory_bytes: entry.memory,
            disk_bytes: entry.disk,
            docker_context: None,
            volatile_forward: false,
            vagrant_project_dir: None,
        }
    });
    out.extend(futures::future::join_all(hosts).await);
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VagrantEntry {
    pub id: String,
    pub name: String,
    pub provider: String,
    pub state: String,
    pub directory: String,
}

pub fn parse_vagrant_global_status(stdout: &str) -> Vec<VagrantEntry> {
    let mut entries = Vec::new();
    let mut in_table = false;

    for line in stdout.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("---") {
            in_table = true;
            continue;
        }
        if !in_table {
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("The above") {
            break;
        }

        let tokens: Vec<&str> = trimmed.split_whitespace().collect();
        if tokens.len() >= 5 {
            let id = tokens[0].to_string();
            let name = tokens[1].to_string();
            let provider = tokens[2].to_string();

            let (state, dir_start_idx) = if tokens.len() >= 6 && tokens[3] == "not" {
                (format!("{} {}", tokens[3], tokens[4]), 5)
            } else {
                (tokens[3].to_string(), 4)
            };

            let mut rest = trimmed;
            for _ in 0..dir_start_idx {
                rest = rest
                    .split_once(char::is_whitespace)
                    .map(|(_, tail)| tail.trim_start())
                    .unwrap_or("");
            }
            let directory = if !rest.is_empty() {
                rest.to_string()
            } else {
                tokens[dir_start_idx..].join(" ")
            };

            entries.push(VagrantEntry {
                id,
                name,
                provider,
                state,
                directory,
            });
        }
    }
    entries
}

pub fn extract_private_network_ip(ip_output: &str, current_address: &str) -> Option<String> {
    let mut candidates: Vec<(u32, String)> = Vec::new();

    for line in ip_output.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let tokens: Vec<&str> = trimmed.split_whitespace().collect();
        if tokens.len() < 3 {
            continue;
        }

        let raw_ifname = if tokens[0].ends_with(':') {
            tokens.get(1).unwrap_or(&"")
        } else {
            tokens[0]
        };
        let ifname = raw_ifname.trim_matches(':').to_lowercase();

        if ifname == "lo"
            || ifname.starts_with("docker")
            || ifname.starts_with("cilium")
            || ifname.starts_with("cni")
            || ifname.starts_with("flannel")
            || ifname.starts_with("calico")
            || ifname.starts_with("veth")
            || ifname.starts_with("tun")
            || ifname.starts_with("tap")
            || ifname.starts_with("br-")
            || ifname.starts_with("virbr")
            || ifname.starts_with("kube")
        {
            continue;
        }

        let inet_pos = match tokens.iter().position(|&t| t == "inet") {
            Some(pos) => pos,
            None => continue,
        };

        let cidr = match tokens.get(inet_pos + 1) {
            Some(c) => *c,
            None => continue,
        };

        let ip_str = cidr.split('/').next().unwrap_or("");
        // A deprecated address or a /32 on a NIC is a floating VIP (keepalived, kube-vip, CNI host
        // IP), not the node's stable address; it scores like one and would tie the real NIC.
        if trimmed.contains("deprecated") || cidr.ends_with("/32") {
            continue;
        }
        let ipv4: std::net::Ipv4Addr = match ip_str.parse() {
            Ok(ip) => ip,
            Err(_) => continue,
        };

        if ipv4.is_loopback() || ipv4.is_link_local() || ipv4.is_unspecified() {
            continue;
        }

        let is_current = ip_str == current_address;
        let is_dynamic = trimmed.contains("dynamic");
        let is_global = trimmed.contains("scope global");
        let is_private = ipv4.is_private();

        let mut score: u32 = 0;
        if is_global {
            score += 10;
        }
        if is_private {
            score += 30;
        }
        if !is_dynamic {
            score += 40;
        }
        if !is_current {
            score += 20;
        }

        if is_global && is_private {
            candidates.push((score, ip_str.to_string()));
        }
    }

    candidates.sort_by_key(|a| std::cmp::Reverse(a.0));
    if let Some((best_score, best_ip)) = candidates.first() {
        if best_ip != current_address || *best_score >= 80 {
            return Some(best_ip.clone());
        }
    }

    None
}

fn extract_ip_from_vagrantfile(
    content: &str,
    machine_name: &str,
    env_map: &std::collections::HashMap<String, String>,
) -> Option<String> {
    let subnet = env_map
        .get("SUBNET_PREFIX")
        .cloned()
        .unwrap_or_else(|| "192.168.77".to_string());

    let lines: Vec<&str> = content.lines().collect();

    for (i, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if trimmed.contains(&format!("'{machine_name}'"))
            || trimmed.contains(&format!("\"{machine_name}\""))
            || trimmed.contains(&format!(":{machine_name}"))
            || (trimmed.contains(machine_name) && trimmed.contains("name:"))
        {
            for next_line in lines.iter().skip(i).take(6) {
                if let Some(pos) = next_line.find("ip:") {
                    let rest = next_line[pos + 3..].trim();
                    let raw_val = rest
                        .split(&[',', '}', '\n'][..])
                        .next()
                        .unwrap_or("")
                        .trim()
                        .trim_matches('"')
                        .trim_matches('\'');
                    let resolved = raw_val.replace("#{subnet}", &subnet);
                    if resolved.parse::<std::net::Ipv4Addr>().is_ok() {
                        return Some(resolved);
                    }
                }
            }
        }
    }

    if machine_name == "master" || machine_name == "master-1" {
        for line in &lines {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("MASTER_IP") {
                if let Some((_, val)) = rest.split_once('=') {
                    let ip = val.trim().trim_matches('"').trim_matches('\'');
                    if ip.parse::<std::net::Ipv4Addr>().is_ok() {
                        return Some(ip.to_string());
                    }
                }
            }
        }
    }

    if machine_name.starts_with("worker-") || machine_name.starts_with("worker") {
        let num_str = machine_name
            .trim_start_matches("worker-")
            .trim_start_matches("worker");
        if let Ok(idx) = num_str.parse::<usize>() {
            let zero_based = if idx > 0 { idx - 1 } else { 0 };
            let mut in_worker_ips = false;
            let mut collected_ips = Vec::new();
            for line in &lines {
                let trimmed = line.trim();
                if trimmed.starts_with("WORKER_IPS") {
                    in_worker_ips = true;
                }
                if in_worker_ips {
                    for part in trimmed.split(&[',', '[', ']'][..]) {
                        let candidate = part.trim().trim_matches('"').trim_matches('\'');
                        if candidate.parse::<std::net::Ipv4Addr>().is_ok() {
                            collected_ips.push(candidate.to_string());
                        }
                    }
                    if trimmed.contains(']') {
                        break;
                    }
                }
            }
            if let Some(ip) = collected_ips.get(zero_based) {
                return Some(ip.clone());
            }
        }
    }

    None
}

/// Reads the Vagrantfile on the blocking pool: a file under a TCC-protected folder (~/Documents)
/// can block `open()` until the user answers the macOS consent prompt, and the FFI runtime is
/// single-threaded, so a direct read would freeze every other command meanwhile.
pub(crate) async fn static_vagrant_info_blocking(
    dir: &str,
    machine: &str,
) -> (Option<String>, bool) {
    let (dir, machine) = (std::path::PathBuf::from(dir), machine.to_string());
    tokio::task::spawn_blocking(move || find_static_vagrant_info(&dir, &machine))
        .await
        .unwrap_or((None, false))
}

pub fn find_static_vagrant_info(vagrant_dir: &Path, machine_name: &str) -> (Option<String>, bool) {
    let mut detected_ip = None;
    let mut has_k3s = false;

    let env_candidates = [
        vagrant_dir.join("configs").join("cluster.env"),
        vagrant_dir.join("cluster.env"),
        vagrant_dir.join(".env"),
    ];

    let mut env_map = std::collections::HashMap::new();
    for env_path in &env_candidates {
        if let Ok(content) = std::fs::read_to_string(env_path) {
            if content.to_ascii_lowercase().contains("k3s") {
                has_k3s = true;
            }
            for line in content.lines() {
                let trimmed = line.trim();
                if trimmed.is_empty() || trimmed.starts_with('#') {
                    continue;
                }
                if let Some((k, v)) = trimmed.split_once('=') {
                    let key = k.trim().to_string();
                    let val = v.trim().trim_matches('"').trim_matches('\'').to_string();
                    env_map.insert(key, val);
                }
            }
        }
    }

    let norm_name = machine_name.to_ascii_uppercase().replace('-', "_");
    let compact_name = machine_name.to_ascii_uppercase().replace('-', "");

    let mut ip_keys = vec![
        format!("{norm_name}_IP"),
        format!("{compact_name}_IP"),
        norm_name.clone(),
    ];

    if machine_name.contains("master") || machine_name.contains("control") {
        ip_keys.push("MASTER_IP".to_string());
        ip_keys.push("MASTER1_IP".to_string());
        ip_keys.push("CONTROL_PLANE_IP".to_string());
        ip_keys.push("CONTROL_IP".to_string());
    }

    for k in &ip_keys {
        if let Some(val) = env_map.get(k) {
            if val.parse::<std::net::Ipv4Addr>().is_ok() {
                detected_ip = Some(val.clone());
                break;
            }
        }
    }

    let vagrantfile_path = vagrant_dir.join("Vagrantfile");
    if let Ok(content) = std::fs::read_to_string(&vagrantfile_path) {
        if content.to_ascii_lowercase().contains("k3s") {
            has_k3s = true;
        }

        if detected_ip.is_none() {
            detected_ip = extract_ip_from_vagrantfile(&content, machine_name, &env_map);
        }
    }

    (detected_ip, has_k3s)
}

fn vagrant_project_name(directory: &str) -> String {
    Path::new(directory)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("vagrant")
        .to_string()
}

/// The `project/machine` display name of a Vagrant machine. Shared with
/// `local_runtime_lifecycle` and group delete, which must recompute it byte-for-byte from fresh
/// `global-status` output / inventory rows (ADR-0012).
pub(crate) fn vagrant_instance_name(directory: &str, machine: &str) -> String {
    format!("{}/{}", vagrant_project_name(directory), machine)
}

/// Case-insensitive. `server` counts only alone or behind a distribution prefix, so that
/// `nfs-server` / `db-server` are not mistaken for a control plane.
pub(crate) fn is_control_plane_name(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    if name.contains("master") || name.contains("control") {
        return true;
    }
    let words: Vec<&str> = name
        .split(['-', '_'])
        .map(|t| t.trim_end_matches(|c: char| c.is_ascii_digit()))
        .filter(|t| !t.is_empty())
        .collect();
    words.contains(&"cp")
        || (words.contains(&"server")
            && words
                .iter()
                .all(|w| matches!(*w, "server" | "k3s" | "k8s" | "rke" | "kube")))
}

async fn detect_vagrant(runner: &dyn CommandRunner) -> Vec<DiscoveredLocalHost> {
    let mut out = Vec::new();
    // Vagrant absent, failing or hung (DISCOVERY_TIMEOUT) simply means no Vagrant entries.
    let Ok(entries) = crate::services::local_runtime_lifecycle::fetch_vagrant_entries(runner).await
    else {
        return out;
    };
    let local_contexts =
        crate::services::kube_import::list_local_kube_contexts().unwrap_or_default();

    // (project directory, index in `out`, kubeconfig path) of machines that have one.
    let mut found: Vec<(String, usize, &str)> = Vec::new();

    for entry in entries {
        // entry.id is untrusted `vagrant global-status` output and reaches `vagrant ssh-config`
        // argv; same rule as the delete path.
        if !crate::services::validate::is_safe_vagrant_id(&entry.id) {
            continue;
        }

        let is_running = entry.state.eq_ignore_ascii_case("running");

        let (static_ip, _) = static_vagrant_info_blocking(&entry.directory, &entry.name).await;
        let mut guest_kubeconfig = None;

        let mut address = "127.0.0.1".to_string();
        let mut port = 22;
        let mut user = "vagrant".to_string();
        let mut identity_file = None;
        let mut has_endpoint = false;

        if is_running {
            if let Ok(ssh_res) = runner
                .run_bounded(
                    "vagrant",
                    &["ssh-config".to_string(), entry.id.clone()],
                    CommandLimits::default(),
                )
                .await
            {
                if ssh_res.success {
                    let blocks = parse_ssh_config_blocks(&ssh_res.stdout);
                    if let Some(b) = blocks.into_iter().next() {
                        if let Some(h) = b.hostname {
                            address = h;
                        }
                        if let Some(p) = b.port {
                            port = p;
                        }
                        if let Some(u) = b.user {
                            user = u;
                        }
                        identity_file = b.identity_file;
                        has_endpoint = true;
                    }
                }
            }
        }

        if identity_file.is_none() {
            let home = std::env::var("HOME").unwrap_or_default();
            let candidate_ed25519 =
                format!("{home}/.vagrant.d/insecure_private_keys/vagrant.key.ed25519");
            let candidate_insecure = format!("{home}/.vagrant.d/insecure_private_key");
            let machine_key = format!(
                "{}/.vagrant/machines/{}/{}/private_key",
                entry.directory, entry.name, entry.provider
            );

            if Path::new(&candidate_ed25519).exists() {
                identity_file = Some(candidate_ed25519);
            } else if Path::new(&machine_key).exists() {
                identity_file = Some(machine_key);
            } else if Path::new(&candidate_insecure).exists() {
                identity_file = Some(candidate_insecure);
            }
        }

        // Live probe for private network IP and kubeconfig files. Without ssh-config (stale
        // "running" cache) the 127.0.0.1:22 default is this Mac, not the guest.
        if has_endpoint {
            let script = format!("ip -4 -o addr show; {GUEST_KUBECONFIG_SCRIPT}");
            if let Some(out) = probe_guest(
                runner,
                &entry.name,
                &address,
                port,
                &user,
                identity_file.as_deref(),
                &script,
            )
            .await
            {
                guest_kubeconfig = found_kubeconfig(&out);
                if let Some(priv_ip) = extract_private_network_ip(&out, &address) {
                    address = priv_ip;
                    port = 22;
                }
            }
        }

        // Static fallback if address still appears to be NAT or loopback
        if let Some(sip) =
            static_ip.filter(|ip| !crate::services::inventory::identity::is_loopback_address(ip))
        {
            if crate::services::inventory::identity::is_loopback_address(&address)
                || address.starts_with("172.16.")
                || address.starts_with("10.0.2.")
            {
                address = sip;
                port = 22;
            }
        }

        // D1 (#164): Vagrant forwarded loopback endpoints (127.0.0.1:<port>) are volatile across
        // halt/up and not refreshed at connect time (unlike Colima/Lima), so mark any Vagrant result
        // whose final address is still loopback as not directly persistable.
        let volatile_forward = crate::services::inventory::identity::is_loopback_address(&address);

        if let Some(path) = guest_kubeconfig {
            found.push((entry.directory.clone(), out.len(), path));
        }

        let status = if is_running {
            "Running".to_string()
        } else {
            "Stopped".to_string()
        };

        out.push(DiscoveredLocalHost {
            provider: "Vagrant".to_string(),
            instance_name: vagrant_instance_name(&entry.directory, &entry.name),
            status,
            host_name: entry.name,
            address,
            port,
            user,
            identity_file,
            runtime: Some(format!("vagrant ({})", entry.provider)),
            kube_context: None,
            kube_remote_path: None,
            arch: None,
            cpus: None,
            memory_bytes: None,
            disk_bytes: None,
            docker_context: None,
            volatile_forward,
            vagrant_project_dir: persistable_vagrant_dir(&entry.directory),
        });
    }

    // One kubeconfig per project: a control-plane name wins among the machines that have a file.
    let mut done = HashSet::new();
    for (dir, first, path) in &found {
        if !done.insert(dir) {
            continue;
        }
        let (index, path) = found
            .iter()
            .filter(|f| &f.0 == dir)
            .find(|f| is_control_plane_name(&out[f.1].host_name))
            .map_or((*first, *path), |f| (f.1, f.2));
        let project_name = vagrant_project_name(dir);
        out[index].kube_remote_path = Some(path.to_string());
        out[index].kube_context = Some(
            local_contexts
                .iter()
                .find(|c| c.context_name.contains(&project_name))
                .map_or_else(|| project_name.clone(), |c| c.context_name.clone()),
        );
    }
    out
}

/// The canonical form of a `global-status` directory, which is what `Profile.local_runtime`
/// accepts; `None` when even that is not a safe `VAGRANT_CWD`.
pub(crate) fn persistable_vagrant_dir(directory: &str) -> Option<String> {
    let dir = std::fs::canonicalize(directory)
        .ok()
        .and_then(|p| p.to_str().map(str::to_string))
        .unwrap_or_else(|| directory.to_string());
    crate::services::validate::is_safe_vagrant_project_dir(&dir).then_some(dir)
}

pub async fn detect_local_hosts(
    runner: &dyn CommandRunner,
) -> Result<Vec<DiscoveredLocalHost>, String> {
    // Colima, Lima, and Vagrant detection are independent of each other - run concurrently.
    let docker_contexts = detect_docker_contexts(runner).await;
    let (colima, lima, vagrant) = tokio::join!(
        detect_colima(runner, &docker_contexts, true),
        detect_lima(runner, true),
        detect_vagrant(runner)
    );

    let mut results = colima;
    results.extend(lima);
    results.extend(vagrant);
    Ok(results)
}

/// Fresh listing of one provider only (lifecycle re-checks need the target, not a full sweep).
pub(crate) async fn detect_provider_hosts(
    runner: &dyn CommandRunner,
    provider: LocalRuntimeProvider,
) -> Vec<DiscoveredLocalHost> {
    match provider {
        LocalRuntimeProvider::Colima => {
            let docker_contexts = detect_docker_contexts(runner).await;
            detect_colima(runner, &docker_contexts, true).await
        }
        // Lifecycle re-checks need no guest kubeconfig probe.
        LocalRuntimeProvider::Lima => detect_lima(runner, false).await,
        LocalRuntimeProvider::Vagrant => detect_vagrant(runner).await,
    }
}

/// Re-resolves a Colima/Lima-sourced profile's stored SSH endpoint against a fresh
/// `detect_colima`/`detect_lima` pass before SSH uses it. Colima/Lima allocate a new host-side
/// SSH port (and can move the forwarded address) on every VM restart, so a port saved into the
/// `Profile` at creation time goes stale; using it verbatim is what makes Test Connection/Connect
/// fail with "Connection refused" after a restart.
///
/// Vagrant sources re-run `vagrant ssh-config` in the project directory (plus a private-IP probe
/// for forwarded/NAT endpoints); a loopback forward is never written to the profile.
///
/// Returns whether any host field was actually changed. `profile.local_runtime == None` is a
/// no-op that runs no command at all. If the instance is missing from discovery, not `Running`,
/// or reports port 0, this leaves the profile unchanged rather than erroring -- the caller's
/// normal SSH attempt surfaces a meaningful connection error on its own.
pub async fn refresh_local_runtime_endpoint(
    runner: &dyn CommandRunner,
    profile: &mut crate::services::config::Profile,
) -> bool {
    refresh_local_runtime_endpoint_detailed(runner, profile).await == EndpointRefresh::Updated
}

/// Outcome of a refresh pass. `NotRunning` is distinct from `Unchanged` (no fresh data / nothing to
/// update) so callers can fail fast on a stopped VM instead of SSH-ing to its stale port (#165).
#[derive(Debug, Clone, PartialEq)]
pub enum EndpointRefresh {
    Updated,
    Unchanged,
    /// The instance was found in discovery but is not `Running`; carries a user-facing message.
    NotRunning(String),
}

pub async fn refresh_local_runtime_endpoint_detailed(
    runner: &dyn CommandRunner,
    profile: &mut crate::services::config::Profile,
) -> EndpointRefresh {
    let Some(source) = profile.local_runtime.clone() else {
        return EndpointRefresh::Unchanged;
    };

    if source.provider == LocalRuntimeProvider::Vagrant {
        return refresh_vagrant_endpoints(runner, profile, &source.instance).await;
    }
    let Some(entry) = find_instance(runner, &source).await else {
        return EndpointRefresh::Unchanged;
    };
    apply_instance_endpoint(profile, &source, entry)
}

/// The Colima/Lima listing entry for `source`, without any guest probe. `None` for Vagrant, an
/// unlisted instance, or an unavailable CLI.
pub(crate) async fn find_instance(
    runner: &dyn CommandRunner,
    source: &crate::services::config::LocalRuntimeSource,
) -> Option<DiscoveredLocalHost> {
    let discovered = match source.provider {
        LocalRuntimeProvider::Colima => detect_colima(runner, &HashSet::new(), false).await,
        LocalRuntimeProvider::Lima => detect_lima(runner, false).await,
        LocalRuntimeProvider::Vagrant => return None,
    };
    discovered
        .into_iter()
        .find(|host| host.instance_name == source.instance)
}

/// Applies a fresh listing entry to `profile` in memory; nothing is persisted here.
pub(crate) fn apply_instance_endpoint(
    profile: &mut crate::services::config::Profile,
    source: &crate::services::config::LocalRuntimeSource,
    entry: DiscoveredLocalHost,
) -> EndpointRefresh {
    if entry.status != "Running" {
        let (name, start_hint) = match source.provider {
            LocalRuntimeProvider::Lima => ("Lima", format!("`limactl start {}`", source.instance)),
            _ => ("Colima", format!("`colima start -p {}`", source.instance)),
        };
        return EndpointRefresh::NotRunning(format!(
            "{name} VM '{}' is {} — start it first (Infrastructure → Start, or {start_hint})",
            source.instance, entry.status
        ));
    }
    if entry.port == 0 {
        return EndpointRefresh::Unchanged;
    }
    // detect_colima falls back to 127.0.0.1:22 with no identity when `colima ssh-config` fails;
    // a real ssh-config always carries an IdentityFile, so its absence means "no fresh data" and
    // overwriting a working endpoint with that fallback would break it.
    if source.provider == crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima
        && entry.identity_file.is_none()
    {
        return EndpointRefresh::Unchanged;
    }

    // Match by host name; fall back to the profile's only host when there's exactly one, since a
    // profile created from a single detected instance may have had its host renamed since.
    let host_index = profile
        .hosts
        .iter()
        .position(|host| host.name == entry.host_name)
        .or_else(|| (profile.hosts.len() == 1).then_some(0));
    let Some(host_index) = host_index else {
        return EndpointRefresh::Unchanged;
    };

    let host = &mut profile.hosts[host_index];
    let mut changed = false;
    if host.address != entry.address {
        host.address = entry.address;
        changed = true;
    }
    if host.port != entry.port {
        host.port = entry.port;
        changed = true;
    }
    if entry.identity_file.is_some() && host.identity_file != entry.identity_file {
        host.identity_file = entry.identity_file;
        changed = true;
    }
    if changed {
        EndpointRefresh::Updated
    } else {
        EndpointRefresh::Unchanged
    }
}

// D-refresh-budget (ADR-0012 amendment): the worst case is two `ssh-config` calls in sequence (one
// host: by name, then the sole machine; several: the whole project, then the hosts it did not
// report) plus one probe (22s), which must stay well under `commands::connection`'s 30s refresh
// timeout. Per-host work runs concurrently.
const VAGRANT_SSH_CONFIG_TIMEOUT: Duration = Duration::from_secs(8);
const VAGRANT_PROBE_TIMEOUT: Duration = Duration::from_secs(6);

enum VagrantEndpoint {
    /// `(address, port, user, identity_file)`.
    Found(String, u16, String, Option<String>),
    /// Vagrant says this machine cannot be reached over SSH (not created, powered off, ...).
    NotReady(String),
    /// Nothing persistable (timeout, unknown failure, or only a loopback/NAT forward).
    Unknown,
}

async fn resolve_vagrant_endpoint(
    runner: &dyn CommandRunner,
    dir: &Path,
    host_name: &str,
    single_host: bool,
    listed: Option<&Option<crate::services::inventory::providers::VagrantSsh>>,
) -> VagrantEndpoint {
    use crate::services::inventory::identity::is_reachable_address;
    use crate::services::inventory::providers::{vagrant_ssh_config_checked, SshConfigFailure};

    let mut machine = host_name.to_string();
    // An unsafe name must not reach the path joins below; the per-host call rejects it unrun.
    let listed = listed.filter(|_| crate::services::validate::is_safe_path_segment(&machine));
    let mut ssh = match listed {
        Some(ssh) => ssh.clone().ok_or(SshConfigFailure::Other),
        None => vagrant_ssh_config_checked(runner, dir, &machine, VAGRANT_SSH_CONFIG_TIMEOUT).await,
    };
    // A renamed host in a one-machine project still maps to that machine. Not after a timeout:
    // a second hung call would not fit the budget.
    if single_host && matches!(ssh, Err(SshConfigFailure::Other)) {
        if let Some(only) = sole_vagrant_machine(dir).filter(|m| m != host_name) {
            machine = only;
            ssh =
                vagrant_ssh_config_checked(runner, dir, &machine, VAGRANT_SSH_CONFIG_TIMEOUT).await;
        }
    }
    let ssh = match ssh {
        Ok(ssh) => ssh,
        Err(SshConfigFailure::NotReady) => return VagrantEndpoint::NotReady(machine),
        Err(_) => return VagrantEndpoint::Unknown,
    };

    // VMware's ssh-config HostName is nondeterministic (forward or DHCP NAT), see profile_sync,
    // whose order this follows: static IP, then probe, then a reachable ssh-config address.
    let vmware = ["vmware_desktop", "vmware_fusion"].iter().any(|p| {
        dir.join(".vagrant/machines")
            .join(&machine)
            .join(p)
            .is_dir()
    });
    let endpoint = if vmware || !is_reachable_address(&ssh.address) {
        let mut found = static_vagrant_info_blocking(&dir.to_string_lossy(), &machine)
            .await
            .0
            .filter(|ip| is_reachable_address(ip));
        if found.is_none() {
            // Bounds the host-key retry inside the probe as well.
            found = tokio::time::timeout(
                VAGRANT_PROBE_TIMEOUT,
                crate::services::inventory::probe_private_ip(
                    runner,
                    &machine,
                    &ssh.address,
                    ssh.port,
                    &ssh.user,
                    ssh.identity_file.clone(),
                ),
            )
            .await
            .ok()
            .flatten()
            .filter(|ip| is_reachable_address(ip));
        }
        found
            .map(|ip| (ip, 22))
            .or_else(|| is_reachable_address(&ssh.address).then(|| (ssh.address.clone(), ssh.port)))
    } else {
        Some((ssh.address.clone(), ssh.port))
    };
    match endpoint {
        Some((address, port)) => VagrantEndpoint::Found(address, port, ssh.user, ssh.identity_file),
        None => VagrantEndpoint::Unknown,
    }
}

/// The name of the project's only machine, if it has exactly one.
fn sole_vagrant_machine(dir: &Path) -> Option<String> {
    let mut names = std::fs::read_dir(dir.join(".vagrant/machines"))
        .ok()?
        .filter_map(Result::ok)
        .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
        .filter_map(|e| e.file_name().into_string().ok());
    let first = names.next()?;
    names.next().is_none().then_some(first)
}

/// ADR-0012 Vagrantfile execution gate. VAGRANT_CWD evaluates the Vagrantfile there (Ruby) and
/// searches parents when it is missing; `.vagrant/machines` shows that the user already ran
/// `vagrant up` in this directory.
pub(crate) fn is_gated_vagrant_project(project_dir: &str) -> bool {
    let dir = Path::new(project_dir);
    crate::services::validate::is_safe_vagrant_project_dir(project_dir)
        && dir.join("Vagrantfile").is_file()
        && dir.join(".vagrant/machines").is_dir()
}

async fn refresh_vagrant_endpoints(
    runner: &dyn CommandRunner,
    profile: &mut crate::services::config::Profile,
    project_dir: &str,
) -> EndpointRefresh {
    let dir = Path::new(project_dir);
    if !is_gated_vagrant_project(project_dir) {
        return EndpointRefresh::Unchanged;
    }
    let single_host = profile.hosts.len() == 1;
    // Several hosts share one Vagrant (Ruby) process; only those it did not report are asked
    // individually, which also tells which machine is not ready.
    let listed = if single_host {
        Default::default()
    } else {
        crate::services::inventory::providers::vagrant_ssh_config_all(
            runner,
            dir,
            VAGRANT_SSH_CONFIG_TIMEOUT,
        )
        .await
    };
    let resolved =
        futures::future::join_all(profile.hosts.iter().map(|h| {
            resolve_vagrant_endpoint(runner, dir, &h.name, single_host, listed.get(&h.name))
        }))
        .await;

    // Fail fast when the machine that matters is down: the control plane, else every host.
    let control_plane = profile
        .kubeconfig
        .as_ref()
        .and_then(|k| profile.hosts.iter().position(|h| h.name == k.control_plane));
    let down = match control_plane {
        Some(i) => match &resolved[i] {
            VagrantEndpoint::NotReady(machine) => Some(machine.clone()),
            _ => None,
        },
        None => resolved
            .iter()
            .map(|r| match r {
                VagrantEndpoint::NotReady(machine) => Some(machine.clone()),
                _ => None,
            })
            .collect::<Option<Vec<_>>>()
            .and_then(|all| all.into_iter().next()),
    };

    let mut changed = false;
    for (host, endpoint) in profile.hosts.iter_mut().zip(resolved) {
        let VagrantEndpoint::Found(address, port, user, identity_file) = endpoint else {
            continue;
        };
        if host.address != address || host.port != port {
            host.address = address;
            host.port = port;
            changed = true;
        }
        // Vagrant's key belongs to Vagrant's user; a custom login keeps its own key.
        if host.user == user && identity_file.is_some() && host.identity_file != identity_file {
            host.identity_file = identity_file;
            changed = true;
        }
    }
    if let Some(machine) = down {
        return EndpointRefresh::NotRunning(format!(
            "Vagrant machine '{machine}' is not running — start it first (`vagrant up {machine}` in {project_dir})"
        ));
    }
    if changed {
        EndpointRefresh::Updated
    } else {
        EndpointRefresh::Unchanged
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::process::CommandOutput;
    use async_trait::async_trait;
    use std::sync::Mutex;

    struct FakeRunner {
        colima_list: &'static str,
        colima_ssh: &'static str,
        lima_list: &'static str,
        docker_contexts: &'static str,
        vagrant_status: &'static str,
        vagrant_ssh: &'static str,
        calls: Mutex<Vec<(String, Vec<String>)>>,
    }

    #[async_trait]
    impl CommandRunner for FakeRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.calls
                .lock()
                .unwrap()
                .push((bin.to_string(), args.to_vec()));
            if bin == "colima" {
                if args.first().map(|s| s.as_str()) == Some("list") {
                    return Ok(CommandOutput {
                        stdout: self.colima_list.into(),
                        stderr: String::new(),
                        success: true,
                    });
                } else if args.first().map(|s| s.as_str()) == Some("ssh-config") {
                    return Ok(CommandOutput {
                        stdout: self.colima_ssh.into(),
                        stderr: String::new(),
                        success: true,
                    });
                }
            } else if bin == "limactl" && args.first().map(|s| s.as_str()) == Some("list") {
                return Ok(CommandOutput {
                    stdout: self.lima_list.into(),
                    stderr: String::new(),
                    success: true,
                });
            } else if bin == "vagrant" {
                if args.first().map(|s| s.as_str()) == Some("global-status") {
                    return Ok(CommandOutput {
                        stdout: self.vagrant_status.into(),
                        stderr: String::new(),
                        success: true,
                    });
                } else if args.first().map(|s| s.as_str()) == Some("ssh-config") {
                    return Ok(CommandOutput {
                        stdout: self.vagrant_ssh.into(),
                        stderr: String::new(),
                        success: true,
                    });
                }
            } else if bin == "docker" {
                return Ok(CommandOutput {
                    stdout: self.docker_contexts.into(),
                    stderr: String::new(),
                    success: true,
                });
            }
            Err(format!("unknown command {bin}"))
        }
    }

    #[test]
    fn parse_ssh_config_extracts_fields() {
        let raw = r#"
Host colima
  IdentityFile "/Users/test/.colima/_lima/_config/user"
  User testuser
  Hostname 127.0.0.1
  Port 56260
"#;
        let parsed = parse_ssh_config_block(raw);
        assert_eq!(parsed.hostname.as_deref(), Some("127.0.0.1"));
        assert_eq!(parsed.port, Some(56260));
        assert_eq!(parsed.user.as_deref(), Some("testuser"));
        assert_eq!(
            parsed.identity_file.as_deref(),
            Some("/Users/test/.colima/_lima/_config/user")
        );
    }

    #[test]
    fn parse_colima_json_rows_handles_array_and_ndjson() {
        let ndjson = "{\"name\":\"default\",\"status\":\"Running\",\"cpus\":4,\"memory\":8589934592}\n{\"name\":\"other\",\"status\":\"Stopped\"}";
        let parsed_ndjson = parse_colima_json_rows(ndjson).unwrap();
        assert_eq!(parsed_ndjson.len(), 2);
        assert_eq!(parsed_ndjson[0].name, "default");
        assert_eq!(parsed_ndjson[0].status.as_deref(), Some("Running"));
        assert_eq!(parsed_ndjson[1].name, "other");
        assert_eq!(parsed_ndjson[1].status.as_deref(), Some("Stopped"));

        let array = "[{\"name\":\"default\",\"status\":\"Running\",\"cpus\":4,\"memory\":8589934592},{\"name\":\"other\",\"status\":\"Stopped\"}]";
        let parsed_array = parse_colima_json_rows(array).unwrap();
        assert_eq!(parsed_array, parsed_ndjson);
    }

    #[test]
    fn parse_vagrant_global_status_extracts_rows() {
        let raw = r#"
id       name     provider       state       directory                                             
---------------------------------------------------------------------------------------------------
5171a8b  master   vmware_desktop not running /Users/m/cka-lab    
f4f4176  master-1 vmware_fusion  running     /Users/m/mdp/beluga 
9112176  worker-1 vmware_fusion  running     /Users/m/mdp/beluga 
 
The above shows information...
"#;
        let entries = parse_vagrant_global_status(raw);
        assert_eq!(entries.len(), 3);
        assert_eq!(entries[0].id, "5171a8b");
        assert_eq!(entries[0].name, "master");
        assert_eq!(entries[0].provider, "vmware_desktop");
        assert_eq!(entries[0].state, "not running");
        assert_eq!(entries[0].directory, "/Users/m/cka-lab");

        assert_eq!(entries[1].id, "f4f4176");
        assert_eq!(entries[1].name, "master-1");
        assert_eq!(entries[1].state, "running");
    }

    #[tokio::test]
    async fn detect_local_hosts_parses_colima_lima_and_vagrant() {
        let colima_list = r#"{"name":"default","status":"Running","arch":"aarch64","cpus":6,"memory":12884901888,"disk":107374182400,"runtime":"docker+k3s"}
malformed line that must be skipped
{"name":"other","status":"Stopped","runtime":"docker"}"#;

        let colima_ssh = r#"Host colima
  IdentityFile "/path/to/key"
  User testuser
  Hostname 127.0.0.1
  Port 56260"#;

        let lima_list = r#"{"name":"k8s","status":"Running","arch":"aarch64","cpus":4,"memory":4294967296,"disk":21474836480,"sshAddress":"127.0.0.1","sshLocalPort":50326,"IdentityFile":"/path/to/lima/key","config":{"user":{"name":"limauser"}}}"#;
        let docker_contexts = r#"{"Name":"colima"}
{"Name":"other-context"}"#;

        let vagrant_status = r#"
id       name     provider       state   directory
------------------------------------------------------------------
f4f4176  master-1 vmware_fusion  running /Users/m/projects/mycluster
"#;

        let vagrant_ssh = r#"
Host master-1
  HostName 172.16.221.133
  User vagrant
  Port 2222
  IdentityFile /Users/m/.vagrant.d/insecure_private_keys/vagrant.key.ed25519
  IdentityFile /Users/m/.vagrant.d/insecure_private_keys/vagrant.key.rsa
"#;

        let runner = FakeRunner {
            colima_list,
            colima_ssh,
            lima_list,
            docker_contexts,
            vagrant_status,
            vagrant_ssh,
            calls: Mutex::new(Vec::new()),
        };

        let result = detect_local_hosts(&runner).await.unwrap();
        assert_eq!(result.len(), 4);

        // First Colima instance
        assert_eq!(result[0].provider, "Colima");
        assert_eq!(result[0].instance_name, "default");
        assert_eq!(result[0].status, "Running");
        assert_eq!(result[0].host_name, "colima-vm");
        assert_eq!(result[0].port, 56260);
        assert_eq!(result[0].user, "testuser");
        assert_eq!(result[0].kube_context.as_deref(), Some("colima"));
        assert_eq!(result[0].arch.as_deref(), Some("aarch64"));
        assert_eq!(result[0].cpus, Some(6));
        assert_eq!(result[0].memory_bytes, Some(12884901888));
        assert_eq!(result[0].disk_bytes, Some(107374182400));
        assert_eq!(result[0].docker_context.as_deref(), Some("colima"));

        // Second Colima instance: derived context "colima-other" is not in the fixture's
        // discovered docker_contexts set ("colima", "other-context"), so it must gate to None
        // rather than being synthesized.
        assert_eq!(result[1].provider, "Colima");
        assert_eq!(result[1].instance_name, "other");
        assert_eq!(result[1].docker_context, None);

        // Lima instance
        assert_eq!(result[2].provider, "Lima");
        assert_eq!(result[2].instance_name, "k8s");
        assert_eq!(result[2].port, 50326);
        assert_eq!(result[2].memory_bytes, Some(4294967296));
        assert_eq!(result[2].docker_context, None);

        // Vagrant instance
        assert_eq!(result[3].provider, "Vagrant");
        assert_eq!(result[3].instance_name, "mycluster/master-1");
        assert_eq!(result[3].host_name, "master-1");
        assert_eq!(result[3].address, "172.16.221.133");
        assert_eq!(result[3].port, 2222);
        assert_eq!(result[3].user, "vagrant");
        assert_eq!(
            result[3].identity_file.as_deref(),
            Some("/Users/m/.vagrant.d/insecure_private_keys/vagrant.key.ed25519")
        );
        assert_eq!(result[3].status, "Running");
        assert_eq!(
            result[3].runtime.as_deref(),
            Some("vagrant (vmware_fusion)")
        );
        // No kubeconfig file was found (the fixture answers no SSH probe), so none is offered.
        assert_eq!(result[3].kube_remote_path, None);
        assert_eq!(result[3].kube_context, None);
        assert_eq!(
            result[3].vagrant_project_dir.as_deref(),
            Some("/Users/m/projects/mycluster")
        );
    }

    #[test]
    fn extract_private_network_ip_selects_correct_private_ip() {
        let sample_output = r#"
1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever
2: enp2s0    inet 172.16.221.133/24 metric 100 brd 172.16.221.255 scope global dynamic enp2s0\       valid_lft 1468sec preferred_lft 1468sec
3: enp26s0    inet 192.168.77.10/24 brd 192.168.77.255 scope global enp26s0\       valid_lft forever preferred_lft forever
5: cilium_host    inet 10.42.0.39/32 scope global cilium_host\       valid_lft forever preferred_lft forever
HAS_K3S
"#;
        let priv_ip = extract_private_network_ip(sample_output, "172.16.221.133");
        assert_eq!(priv_ip.as_deref(), Some("192.168.77.10"));
    }

    #[test]
    fn extract_private_network_ip_ignores_vip_on_vmware_host_only_nic() {
        let out = "1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever\n\
2: enp2s0    inet 172.16.221.135/24 metric 100 brd 172.16.221.255 scope global dynamic enp2s0\\       valid_lft 1324sec preferred_lft 1324sec\n\
3: enp26s0    inet 192.168.56.100/32 scope global deprecated enp26s0\\       valid_lft forever preferred_lft forever\n\
3: enp26s0    inet 192.168.56.10/24 brd 192.168.56.255 scope global enp26s0\\       valid_lft forever preferred_lft forever\n\
5: cilium_host    inet 10.244.0.107/32 scope global cilium_host\\       valid_lft forever preferred_lft forever\n";
        assert_eq!(
            extract_private_network_ip(out, "172.16.221.135").as_deref(),
            Some("192.168.56.10")
        );
    }

    struct FakeRunnerWithSsh {
        vagrant_status: &'static str,
        vagrant_ssh: &'static str,
        ssh_probe_stdout: &'static str,
    }

    #[async_trait]
    impl CommandRunner for FakeRunnerWithSsh {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            if bin == "vagrant" {
                if args.first().map(|s| s.as_str()) == Some("global-status") {
                    return Ok(CommandOutput {
                        stdout: self.vagrant_status.into(),
                        stderr: String::new(),
                        success: true,
                    });
                } else if args.first().map(|s| s.as_str()) == Some("ssh-config") {
                    return Ok(CommandOutput {
                        stdout: self.vagrant_ssh.into(),
                        stderr: String::new(),
                        success: true,
                    });
                }
            } else if bin == "ssh" {
                return Ok(CommandOutput {
                    stdout: self.ssh_probe_stdout.into(),
                    stderr: String::new(),
                    success: true,
                });
            }
            Err(format!("unknown command {bin}"))
        }
    }

    #[tokio::test]
    async fn detect_vagrant_probes_live_ip_and_k3s() {
        let vagrant_status = r#"
id       name     provider       state   directory
------------------------------------------------------------------
f4f4176  master-1 vmware_fusion  running /Users/m/projects/mycluster
"#;
        let vagrant_ssh = r#"
Host master-1
  HostName 172.16.221.133
  User vagrant
  Port 2222
"#;
        let ssh_probe_stdout = r#"
1: lo    inet 127.0.0.1/8 scope host lo\
2: enp2s0    inet 172.16.221.133/24 scope global dynamic enp2s0\
3: enp26s0    inet 192.168.77.10/24 brd 192.168.77.255 scope global enp26s0\
HAS_K3S
"#;

        let runner = FakeRunnerWithSsh {
            vagrant_status,
            vagrant_ssh,
            ssh_probe_stdout,
        };

        let results = detect_vagrant(&runner).await;
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].address, "192.168.77.10");
        assert_eq!(results[0].port, 22);
        assert!(!results[0].volatile_forward);
        assert_eq!(
            results[0].kube_remote_path.as_deref(),
            Some("/etc/rancher/k3s/k3s.yaml")
        );
    }

    #[tokio::test]
    async fn detect_vagrant_flags_loopback_only_when_probe_fails_and_clears_when_host_only_ip_probed(
    ) {
        let vagrant_status = r#"
id       name     provider       state   directory
------------------------------------------------------------------
f4f4176  master-1 virtualbox     running /nonexistent/clusterdeck-issue-164
"#;
        let vagrant_ssh_loopback = r#"
Host master-1
  HostName 127.0.0.1
  User vagrant
  Port 2222
"#;

        // Probe returns no private IP (e.g. failed/empty output) and directory has no Vagrantfile:
        // result stays 127.0.0.1:2222 and must be flagged as volatile_forward.
        let failing_probe_runner = FakeRunner {
            colima_list: "",
            colima_ssh: "",
            lima_list: "",
            docker_contexts: "",
            vagrant_status,
            vagrant_ssh: vagrant_ssh_loopback,
            calls: Mutex::new(Vec::new()),
        };
        let fallback_results = detect_vagrant(&failing_probe_runner).await;
        assert_eq!(fallback_results.len(), 1);
        assert_eq!(fallback_results[0].address, "127.0.0.1");
        assert_eq!(fallback_results[0].port, 2222);
        assert!(fallback_results[0].volatile_forward);

        // When the SSH probe over 127.0.0.1:2222 returns a host-only private IP, volatile_forward
        // is cleared and the host-only IP:22 is used.
        let host_only_probe_runner = FakeRunnerWithSsh {
            vagrant_status,
            vagrant_ssh: vagrant_ssh_loopback,
            ssh_probe_stdout: "1: lo    inet 127.0.0.1/8 scope host lo\n\
2: eth0    inet 10.0.2.15/24 brd 10.0.2.255 scope global dynamic eth0\n\
3: eth1    inet 192.168.56.10/24 brd 192.168.56.255 scope global eth1\n",
        };
        let resolved_results = detect_vagrant(&host_only_probe_runner).await;
        assert_eq!(resolved_results.len(), 1);
        assert_eq!(resolved_results[0].address, "192.168.56.10");
        assert_eq!(resolved_results[0].port, 22);
        assert!(!resolved_results[0].volatile_forward);
    }

    #[test]
    fn find_static_vagrant_info_detects_ip_and_k3s() {
        let temp_dir = std::env::temp_dir().join(format!(
            "cd_test_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(temp_dir.join("configs")).unwrap();
        let env_content = r#"
MASTER_IP="192.168.77.10"
WORKER1_IP="192.168.77.21"
K8S_VERSION="1.36" # k3s channel
"#;
        std::fs::write(temp_dir.join("configs/cluster.env"), env_content).unwrap();

        let (master_ip, master_k3s) = find_static_vagrant_info(&temp_dir, "master-1");
        assert_eq!(master_ip.as_deref(), Some("192.168.77.10"));
        assert!(master_k3s);

        let (worker_ip, worker_k3s) = find_static_vagrant_info(&temp_dir, "worker-1");
        assert_eq!(worker_ip.as_deref(), Some("192.168.77.21"));
        assert!(worker_k3s);

        let _ = std::fs::remove_dir_all(temp_dir);
    }

    #[tokio::test]
    async fn detect_colima_skips_row_with_unsafe_profile_name() {
        let colima_list = r#"{"name":"default","status":"Running","runtime":"docker+k3s"}
{"name":"-oProxyCommand=evil","status":"Running","runtime":"docker"}"#;
        let colima_ssh = r#"Host colima
  User testuser
  Hostname 127.0.0.1
  Port 56260"#;

        let runner = FakeRunner {
            colima_list,
            colima_ssh,
            lima_list: "",
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };

        let result = detect_colima(&runner, &HashSet::new(), true).await;
        // The hostile row is dropped; only "default" survives.
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].instance_name, "default");

        let calls = runner.calls.lock().unwrap();
        assert!(!calls.is_empty());
        for (_, args) in calls.iter() {
            for arg in args {
                assert!(!arg.contains("-oProxyCommand=evil"));
            }
        }
    }

    struct ColimaGuestProbeRunner {
        colima_list: &'static str,
        probe_stdout: Option<&'static str>,
        calls: Mutex<Vec<(String, Vec<String>)>>,
    }

    #[async_trait]
    impl CommandRunner for ColimaGuestProbeRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.calls
                .lock()
                .unwrap()
                .push((bin.to_string(), args.to_vec()));
            let ok = |stdout: &str| {
                Ok(CommandOutput {
                    stdout: stdout.into(),
                    stderr: String::new(),
                    success: true,
                })
            };
            match (bin, args.first().map(|s| s.as_str())) {
                ("colima", Some("list")) => ok(self.colima_list),
                ("colima", Some("ssh-config")) => {
                    ok("Host colima-beluga\n  User tester\n  Hostname 127.0.0.1\n  Port 56260\n")
                }
                ("ssh", _) => match self.probe_stdout {
                    Some(out) => ok(out),
                    None => Err("ssh failed".into()),
                },
                _ => Err(format!("unknown command {bin}")),
            }
        }
    }

    async fn colima_probe_case(
        list: &'static str,
        probe_stdout: Option<&'static str>,
    ) -> (Vec<DiscoveredLocalHost>, usize) {
        let runner = ColimaGuestProbeRunner {
            colima_list: list,
            probe_stdout,
            calls: Mutex::new(Vec::new()),
        };
        let result = detect_colima(&runner, &HashSet::new(), true).await;
        let ssh_calls = runner
            .calls
            .lock()
            .unwrap()
            .iter()
            .filter(|(bin, _)| bin == "ssh")
            .count();
        (result, ssh_calls)
    }

    #[tokio::test]
    async fn detect_colima_probes_guest_k3s_when_runtime_lacks_it() {
        let list = r#"{"name":"beluga","status":"Running","runtime":"containerd"}"#;
        let (result, ssh_calls) = colima_probe_case(list, Some("HAS_K3S\n")).await;
        assert_eq!(ssh_calls, 1);
        assert_eq!(result[0].kube_context.as_deref(), Some("colima-beluga"));
        assert_eq!(
            result[0].kube_remote_path.as_deref(),
            Some("/etc/rancher/k3s/k3s.yaml")
        );
    }

    #[tokio::test]
    async fn detect_colima_guest_probe_absent_or_failed_yields_no_kubeconfig() {
        let list = r#"{"name":"beluga","status":"Running","runtime":"containerd"}"#;
        for probe in [Some(""), None] {
            let (result, ssh_calls) = colima_probe_case(list, probe).await;
            assert_eq!(ssh_calls, 1);
            assert_eq!(result[0].kube_context, None);
            assert_eq!(result[0].kube_remote_path, None);
        }
    }

    #[tokio::test]
    async fn detect_colima_skips_guest_probe_for_k3s_runtime_and_stopped_vm() {
        let k3s = r#"{"name":"beluga","status":"Running","runtime":"docker+k3s"}"#;
        let (result, ssh_calls) = colima_probe_case(k3s, Some("HAS_K3S")).await;
        assert_eq!(ssh_calls, 0);
        assert_eq!(result[0].kube_context.as_deref(), Some("colima-beluga"));

        let stopped = r#"{"name":"beluga","status":"Stopped","runtime":"containerd"}"#;
        let (result, ssh_calls) = colima_probe_case(stopped, Some("HAS_K3S")).await;
        assert_eq!(ssh_calls, 0);
        assert_eq!(result[0].kube_context, None);
    }

    #[tokio::test]
    async fn detect_vagrant_skips_row_with_unsafe_id() {
        // `parse_vagrant_global_status` takes the table's first whitespace-delimited token as
        // `id` with no format check, so a hostile-looking id (here, one shaped like a CLI flag)
        // parses through it exactly like any other id; the defensive guard is the only stop.
        let vagrant_status = r#"
id       name     provider       state   directory
------------------------------------------------------------------
f4f4176  master-1 vmware_fusion  running /Users/m/projects/mycluster
--help   worker-1 vmware_fusion  running /Users/m/projects/mycluster
"#;
        let vagrant_ssh = r#"
Host master-1
  HostName 172.16.221.133
  User vagrant
  Port 2222
"#;

        let runner = FakeRunner {
            colima_list: "",
            colima_ssh: "",
            lima_list: "",
            docker_contexts: "",
            vagrant_status,
            vagrant_ssh,
            calls: Mutex::new(Vec::new()),
        };

        let result = detect_vagrant(&runner).await;
        // The hostile row (id "--help") is dropped; only "master-1" survives.
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].host_name, "master-1");

        let calls = runner.calls.lock().unwrap();
        assert!(!calls.is_empty());
        for (_, args) in calls.iter() {
            for arg in args {
                assert!(!arg.contains("--help"));
            }
        }
    }

    fn sample_profile(
        hosts: Vec<crate::services::config::Host>,
        local_runtime: Option<crate::services::config::LocalRuntimeSource>,
    ) -> crate::services::config::Profile {
        crate::services::config::Profile {
            id: "test".to_string(),
            name: "Test".to_string(),
            hosts,
            bastion: None,
            bootstrap: crate::services::config::BootstrapPolicy::default(),
            kubeconfig: None,
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime,
        }
    }

    fn sample_host(name: &str, address: &str, port: u16) -> crate::services::config::Host {
        crate::services::config::Host {
            name: name.to_string(),
            address: address.to_string(),
            port,
            user: "olduser".to_string(),
            identity_file: Some("/path/to/old/key".to_string()),
            auth: crate::services::config::AuthMode::Key,
        }
    }

    #[tokio::test]
    async fn refresh_local_runtime_endpoint_updates_colima_port_and_address() {
        // Colima allocates a new host-side SSH port after a VM restart (56260 -> 58096); the
        // stored Profile host must pick up the fresh port/address/identity_file, same
        // ssh-config fixture shape as parse_ssh_config_extracts_fields above.
        let colima_list = r#"{"name":"default","status":"Running","runtime":"docker"}"#;
        let colima_ssh = r#"Host colima
  IdentityFile "/path/to/new/key"
  User testuser
  Hostname 127.0.0.1
  Port 58096"#;
        let runner = FakeRunner {
            colima_list,
            colima_ssh,
            lima_list: "",
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };

        let mut profile = sample_profile(
            vec![sample_host("colima-vm", "127.0.0.1", 56260)],
            Some(crate::services::config::LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
                instance: "default".to_string(),
            }),
        );

        let changed = refresh_local_runtime_endpoint(&runner, &mut profile).await;
        assert!(changed);
        assert_eq!(profile.hosts[0].port, 58096);
        assert_eq!(profile.hosts[0].address, "127.0.0.1");
        assert_eq!(
            profile.hosts[0].identity_file.as_deref(),
            Some("/path/to/new/key")
        );
    }

    #[tokio::test]
    async fn refresh_local_runtime_endpoint_is_noop_and_runs_no_command_when_local_runtime_is_none()
    {
        let runner = FakeRunner {
            colima_list: r#"{"name":"default","status":"Running","runtime":"docker"}"#,
            colima_ssh: "",
            lima_list: "",
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };
        let mut profile = sample_profile(vec![sample_host("colima-vm", "127.0.0.1", 56260)], None);

        let changed = refresh_local_runtime_endpoint(&runner, &mut profile).await;
        assert!(!changed);
        assert_eq!(profile.hosts[0].port, 56260);
        assert!(runner.calls.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn refresh_local_runtime_endpoint_leaves_profile_unchanged_when_instance_absent() {
        let runner = FakeRunner {
            colima_list: r#"{"name":"other","status":"Running","runtime":"docker"}"#,
            colima_ssh: "",
            lima_list: "",
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };
        let mut profile = sample_profile(
            vec![sample_host("colima-vm", "127.0.0.1", 56260)],
            Some(crate::services::config::LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
                instance: "default".to_string(),
            }),
        );

        let changed = refresh_local_runtime_endpoint(&runner, &mut profile).await;
        assert!(!changed);
        assert_eq!(profile.hosts[0].port, 56260);
        assert_eq!(profile.hosts[0].address, "127.0.0.1");
    }

    #[tokio::test]
    async fn refresh_local_runtime_endpoint_leaves_profile_unchanged_when_instance_stopped() {
        let runner = FakeRunner {
            colima_list: r#"{"name":"default","status":"Stopped","runtime":"docker"}"#,
            colima_ssh: r#"Host colima
  Hostname 127.0.0.1
  User testuser
  Port 58096"#,
            lima_list: "",
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };
        let mut profile = sample_profile(
            vec![sample_host("colima-vm", "127.0.0.1", 56260)],
            Some(crate::services::config::LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
                instance: "default".to_string(),
            }),
        );

        let changed = refresh_local_runtime_endpoint(&runner, &mut profile).await;
        assert!(!changed);
        assert_eq!(profile.hosts[0].port, 56260);
    }

    #[tokio::test]
    async fn refresh_local_runtime_endpoint_keeps_endpoint_when_colima_ssh_config_yields_nothing() {
        let runner = FakeRunner {
            colima_list: r#"{"name":"default","status":"Running","runtime":"docker+k3s"}"#,
            colima_ssh: "",
            lima_list: "",
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };
        let mut profile = sample_profile(
            vec![sample_host("colima-vm", "127.0.0.1", 56260)],
            Some(crate::services::config::LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
                instance: "default".to_string(),
            }),
        );

        let changed = refresh_local_runtime_endpoint(&runner, &mut profile).await;
        assert!(!changed);
        assert_eq!(profile.hosts[0].port, 56260);
    }

    #[tokio::test]
    async fn refresh_local_runtime_endpoint_updates_lima_port() {
        let lima_list = r#"{"name":"work","status":"Running","sshAddress":"127.0.0.1","sshLocalPort":50326,"IdentityFile":"/path/to/lima/key","config":{"user":{"name":"limauser"}}}"#;
        let runner = FakeRunner {
            colima_list: "",
            colima_ssh: "",
            lima_list,
            docker_contexts: "",
            vagrant_status: "",
            vagrant_ssh: "",
            calls: Mutex::new(Vec::new()),
        };
        let mut profile = sample_profile(
            vec![sample_host("lima-work", "127.0.0.1", 40000)],
            Some(crate::services::config::LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Lima,
                instance: "work".to_string(),
            }),
        );

        let changed = refresh_local_runtime_endpoint(&runner, &mut profile).await;
        assert!(changed);
        assert_eq!(profile.hosts[0].port, 50326);
        assert_eq!(
            profile.hosts[0].identity_file.as_deref(),
            Some("/path/to/lima/key")
        );

        // Only limactl was invoked, never colima -- Lima refresh must not touch Colima.
        let calls = runner.calls.lock().unwrap();
        assert!(calls.iter().all(|(bin, _)| bin == "limactl"));
    }
}

#[cfg(test)]
#[path = "local_runtime_reconnect_tests.rs"]
mod reconnect_tests;
