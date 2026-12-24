#![allow(dead_code)]

use std::path::Path;

use crate::services::config::{AuthMode, Host, LocalRuntimeSource};
pub use crate::services::inventory::apply::{apply, Target};
pub use crate::services::inventory::identity::{
    is_reachable_address, parse_colima_ssh_config, reachable_ip, slug, vagrant_identity,
    vagrant_profile_id,
};
use crate::services::inventory::model::Machine;
use crate::services::inventory::{discover, CreateProfileOutcome};
use crate::services::paths::ClusterDeckPaths;
use crate::services::process::{CommandLimits, CommandOutput, CommandRunner};
use crate::services::store;

/// Bounded SSH probe. Recreated VMs reuse NAT/forwarded endpoints, so a changed host key is
/// expected, not an attack signal; prune and retry once (same policy as
/// `ssh::run_with_host_key_retry`).
pub(crate) async fn ssh_probe(
    runner: &dyn CommandRunner,
    host: &Host,
    args: &[String],
) -> Result<CommandOutput, String> {
    let res = runner
        .run_bounded_with_env("ssh", args, &[], CommandLimits::default())
        .await;
    match &res {
        Ok(o) if !o.success && crate::services::ssh::is_host_key_changed_error(&o.stderr) => {
            crate::services::ssh::prune_stale_host_keys(runner, host, None, &o.stderr).await;
            runner
                .run_bounded_with_env("ssh", args, &[], CommandLimits::default())
                .await
        }
        _ => res,
    }
}

/// Asks the running VM (over its forwarded SSH endpoint) for its private-network address, using
/// the same scoring as `local_runtime::detect_vagrant`.
pub(crate) async fn probe_private_ip(
    runner: &dyn CommandRunner,
    name: &str,
    address: &str,
    port: u16,
    user: &str,
    identity_file: Option<String>,
) -> Option<String> {
    let safe = crate::services::validate::is_safe_ssh_identifier;
    if !safe(address) || !safe(user) || identity_file.as_deref().is_some_and(|k| !safe(k)) {
        return None;
    }
    let host = Host {
        name: name.to_string(),
        address: address.to_string(),
        port,
        user: user.to_string(),
        identity_file,
        auth: AuthMode::Key,
    };
    let args = crate::services::ssh::build_ssh_target_args(&host, None, &["ip -4 -o addr show"]);
    let out = ssh_probe(runner, &host, &args)
        .await
        .ok()
        .filter(|o| o.success)?;
    crate::services::local_runtime::extract_private_network_ip(&out.stdout, address)
        .filter(|ip| is_reachable_address(ip))
}

pub async fn build_target(
    runner: &dyn CommandRunner,
    environment: &str,
    machines: &[Machine],
) -> Result<Target, String> {
    let group: Vec<&Machine> = machines
        .iter()
        .filter(|m| m.environment == environment)
        .collect();
    let first = group.first().ok_or("environment not found")?;
    let mut hosts = vec![];
    if first.runtime == "colima" {
        if first.state != "running" {
            return Err(format!(
                "Colima '{}' is {}; start it first (colima start -p {}).",
                first.name, first.state, first.name
            ));
        }
        let mut ssh_args = vec!["ssh-config".to_string()];
        if first.name != "default" {
            ssh_args.push("--profile".to_string());
            ssh_args.push(first.name.clone());
        }
        let config = runner
            .run_bounded("colima", &ssh_args, CommandLimits::default())
            .await?;
        if !config.success {
            return Err(format!(
                "could not read Colima SSH settings: {}",
                config.stderr
            ));
        }
        let (address, port, user, identity) =
            parse_colima_ssh_config(&config.stdout).ok_or("could not read Colima SSH settings")?;
        hosts.push(Host {
            name: "colima-vm".into(),
            address,
            port,
            user,
            identity_file: identity,
            auth: AuthMode::Key,
        });
        return Ok(Target {
            vagrant_project_dir: None,
            id: format!("colima-{}", slug(&first.name)),
            name: format!("{} (Colima)", first.name),
            hosts,
            local_runtime: Some(LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
                instance: first.name.clone(),
            }),
            kubeconfig_path: "/etc/rancher/k3s/k3s.yaml".into(),
            context: "colima".into(),
            control_plane: None,
        });
    }

    if first.orchestrator.as_deref() != Some("vagrant") {
        return Err("ClusterDeck handoff currently supports Vagrant projects and Colima.".into());
    }
    let dir = Path::new(environment);
    let mut has_k3s = false;
    for m in group.iter().filter(|m| m.state == "running") {
        let mut port = 22;
        let mut user = "vagrant".to_string();
        let pdir = dir.to_path_buf();
        let mname = m.name.clone();
        let mut identity = tokio::task::spawn_blocking(move || {
            let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
            vagrant_identity(&pdir, &mname, home.as_deref())
        })
        .await
        .unwrap_or(None);

        let pdir2 = dir.to_path_buf();
        let mname2 = m.name.clone();
        let (static_ip, m_k3s) = tokio::task::spawn_blocking(move || {
            crate::services::local_runtime::find_static_vagrant_info(&pdir2, &mname2)
        })
        .await
        .unwrap_or((None, false));
        if m_k3s {
            has_k3s = true;
        }

        // vagrant-vmware-desktop's ssh-config HostName is nondeterministic per machine (forwarded
        // loopback or the DHCP NAT address), while Kubernetes and the per-node DNS aliases need the
        // stable private_network IP (DNS cannot carry a forwarded port; the NAT IP changes). So for
        // VMware, or any loopback-forwarded endpoint, prefer: (1) static Vagrantfile/cluster.env IP,
        // (2) private IP probed over the ssh-config endpoint, (3) a non-loopback ssh-config
        // HostName with its own Port, (4) inventory IPs. Other providers (virtualbox, libvirt,
        // parallels) have a reliable HostName, so they keep the cheaper probe-free legacy order.
        let mut endpoint: Option<(String, u16)> = None;
        if let Some(ssh) =
            crate::services::inventory::providers::vagrant_ssh_config(runner, dir, &m.name).await
        {
            user = ssh.user;
            if ssh.identity_file.is_some() {
                identity = ssh.identity_file;
            }
            endpoint = Some((ssh.address, ssh.port));
        }
        let loopback_endpoint = endpoint
            .as_ref()
            .is_some_and(|(a, _)| !is_reachable_address(a));
        let address = if m.runtime == "vmware" || loopback_endpoint {
            let mut found = static_ip.filter(|ip| is_reachable_address(ip));
            if found.is_none() {
                if let Some((eaddr, eport)) = &endpoint {
                    found =
                        probe_private_ip(runner, &m.name, eaddr, *eport, &user, identity.clone())
                            .await;
                }
            }
            if found.is_some() {
                found
            } else {
                match endpoint.as_ref().filter(|(a, _)| is_reachable_address(a)) {
                    Some((a, p)) => {
                        port = *p;
                        Some(a.clone())
                    }
                    None => reachable_ip(&m.ips).cloned(),
                }
            }
        } else {
            let mut address = reachable_ip(&m.ips).cloned();
            if let Some((a, p)) = &endpoint {
                address = Some(a.clone());
                port = *p;
            }
            if address.is_none() {
                address = static_ip.filter(|ip| is_reachable_address(ip));
            }
            address
        };
        let forwarded = endpoint.filter(|(a, _)| !is_reachable_address(a));

        let Some(addr) = address else {
            if forwarded.is_some() {
                return Err(format!(
                    "Machine '{}' has no reachable private IP; run `vagrant up` with a private_network or start the VM first",
                    m.name
                ));
            }
            continue;
        };
        hosts.push(Host {
            name: m.name.clone(),
            address: addr,
            port,
            user,
            identity_file: identity,
            auth: AuthMode::Key,
        });
    }
    if hosts.is_empty() {
        return Err(
            "No running machine with a known IP in this environment. Run `vagrant up` first."
                .into(),
        );
    }
    let base = dir
        .file_name()
        .and_then(|s| s.to_str())
        .map(slug)
        .filter(|s| !s.is_empty())
        .ok_or("cannot derive a profile id from the project path")?;
    let pdir = dir.to_path_buf();
    let b = base.clone();
    let id = tokio::task::spawn_blocking(move || vagrant_profile_id(&pdir, &b))
        .await
        .map_err(|e| e.to_string())?;

    // Same preference as detection: a machine that has a kubeconfig, control-plane names first.
    let found = futures::future::join_all(hosts.iter().map(|h| async move {
        let path = crate::services::local_runtime::guest_kubeconfig_path(runner, h).await?;
        Some((h.name.clone(), path))
    }))
    .await;
    let found = found
        .iter()
        .flatten()
        .find(|(name, _)| crate::services::local_runtime::is_control_plane_name(name))
        .or_else(|| found.iter().flatten().next());
    let kubeconfig_path = match found {
        Some((_, path)) => path.to_string(),
        None if has_k3s => "/etc/rancher/k3s/k3s.yaml".to_string(),
        None => "/etc/kubernetes/admin.conf".to_string(),
    };
    let control_plane = found.map(|(name, _)| name.clone());

    let source = LocalRuntimeSource {
        provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Vagrant,
        instance: crate::services::local_runtime::persistable_vagrant_dir(environment)
            .unwrap_or_else(|| environment.to_string()),
    };

    Ok(Target {
        vagrant_project_dir: Some(dir.to_path_buf()),
        id,
        name: format!("{base} (Vagrant)"),
        hosts,
        local_runtime: source.is_safe().then_some(source),
        kubeconfig_path,
        context: base,
        control_plane,
    })
}

pub fn count_profiles_in_file(path: &Path) -> Result<usize, String> {
    if !path.exists() {
        return Ok(0);
    }
    let content = std::fs::read_to_string(path).map_err(|e| e.to_string())?;
    let val: serde_yaml::Value = serde_yaml::from_str(&content).map_err(|e| e.to_string())?;
    let count = val
        .get("profiles")
        .and_then(|p| p.as_mapping())
        .map(|m| m.len())
        .unwrap_or(0);
    Ok(count)
}

pub async fn create_profile_from_environment(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    environment: &str,
) -> Result<CreateProfileOutcome, String> {
    // R3: store drops invalid profiles and re-saves the file. Refuse to persist if any profile was dropped.
    // Move sync fs calls into spawn_blocking per R8.
    let paths_clone = paths.clone();
    let (raw_count, mut profiles) = tokio::task::spawn_blocking(move || {
        let raw_file = paths_clone.profiles_file();
        let raw_count = count_profiles_in_file(&raw_file)?;
        let profiles = store::load_profiles(&paths_clone)?;
        Ok::<_, String>((raw_count, profiles))
    })
    .await
    .map_err(|e| e.to_string())??;

    if profiles.len() < raw_count {
        let dropped = raw_count - profiles.len();
        return Err(format!(
            "refusing to persist: profiles.yaml contains {dropped} invalid profile(s) that would be lost on save"
        ));
    }

    let inventory = discover(runner, false).await;
    let target = build_target(runner, environment, &inventory.machines).await?;

    let (profiles, (profile_id, created, updated_hosts)) = tokio::task::spawn_blocking(move || {
        let outcome = apply(&mut profiles, &target, &|path| path.canonicalize().ok())?;
        Ok::<_, String>((profiles, outcome))
    })
    .await
    .map_err(|e| e.to_string())??;
    let profile = profiles
        .iter()
        .find(|p| p.id == profile_id)
        .cloned()
        .ok_or_else(|| "profile not found after apply".to_string())?;

    let paths_clone = paths.clone();
    tokio::task::spawn_blocking(move || store::upsert_profile(&paths_clone, profile))
        .await
        .map_err(|e| e.to_string())??;

    Ok(CreateProfileOutcome {
        profile_id,
        created,
        updated_hosts,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use async_trait::async_trait;

    struct FakeCreateRunner {
        global_status: String,
    }

    #[async_trait]
    impl CommandRunner for FakeCreateRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            if bin == "vagrant" && args.first().map(String::as_str) == Some("global-status") {
                return Ok(CommandOutput {
                    stdout: self.global_status.clone(),
                    stderr: "".into(),
                    success: true,
                });
            }
            Ok(CommandOutput {
                stdout: "".into(),
                stderr: "".into(),
                success: true,
            })
        }
    }

    #[tokio::test]
    async fn r3_create_profile_refuses_when_dropped_invalid_profiles_exist_and_preserves_bytes() {
        let temp_dir = std::env::temp_dir().join(format!("cd-r3-full-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&temp_dir);
        let paths = ClusterDeckPaths::at(temp_dir.clone());
        let profiles_file = paths.profiles_file();
        std::fs::create_dir_all(profiles_file.parent().unwrap()).unwrap();

        // 1 valid profile, 1 invalid profile (traversal id)
        let yaml = r#"
profiles:
  valid:
    name: "Valid"
    hosts: []
    manage_hosts_file: false
  "../../invalid":
    name: "Invalid"
    hosts: []
    manage_hosts_file: false
"#;
        std::fs::write(&profiles_file, yaml).unwrap();
        let original_bytes = std::fs::read(&profiles_file).unwrap();

        let runner = FakeCreateRunner {
            global_status: "".into(),
        };

        // Attempt creation on environment
        let err = create_profile_from_environment(&runner, &paths, "demo")
            .await
            .unwrap_err();
        assert!(err.contains("refusing to persist: profiles.yaml contains 1 invalid profile(s) that would be lost on save"));

        // Prove file bytes are completely unchanged
        let after_bytes = std::fs::read(&profiles_file).unwrap();
        assert_eq!(
            original_bytes, after_bytes,
            "profiles.yaml file bytes must remain unchanged"
        );

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    /// `ssh_config` answers `vagrant ssh-config`, `ip_addr` answers the `ssh ... ip addr` probe.
    struct SshConfigRunner {
        ssh_config: &'static str,
        ip_addr: &'static str,
    }

    const NAT_CONFIG: &str =
        "Host n1\n  HostName 127.0.0.1\n  User ops\n  Port 2222\n  IdentityFile \"/keys/n1\"\n";
    const IP_ADDR: &str = "3: eth1    inet 192.168.56.11/24 brd 192.168.56.255 scope global eth1\n";

    #[async_trait]
    impl CommandRunner for SshConfigRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            Err(format!("unbounded run: {bin}"))
        }
        async fn run_bounded_with_env(
            &self,
            bin: &str,
            _args: &[String],
            env: &[(String, String)],
            _limits: CommandLimits,
        ) -> Result<CommandOutput, String> {
            let stdout = if bin == "vagrant" {
                assert!(env.iter().any(|(k, _)| k == "VAGRANT_CWD"));
                self.ssh_config
            } else {
                self.ip_addr
            };
            Ok(CommandOutput {
                stdout: stdout.into(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    async fn target_for(runner: &SshConfigRunner, ips: &[&str]) -> Result<Target, String> {
        target_for_runtime(runner, "virtualbox", ips).await
    }

    async fn target_for_runtime(
        runner: &dyn CommandRunner,
        runtime: &str,
        ips: &[&str],
    ) -> Result<Target, String> {
        let dir = std::env::temp_dir().join(format!("cd-target-lab-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let env = dir.to_string_lossy().into_owned();
        let mut m = Machine::new(runtime, "id1", "n1");
        m.orchestrator = Some("vagrant".into());
        m.environment = env.clone();
        m.state = "running".into();
        m.ips = ips.iter().map(|s| s.to_string()).collect();
        build_target(runner, &env, &[m]).await
    }

    /// Two machines; only the guest at `.12` has a kubeconfig.
    struct KubeconfigOnSecondRunner;

    #[async_trait]
    impl CommandRunner for KubeconfigOnSecondRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            let stdout = if bin == "ssh" && args.iter().any(|a| a.ends_with("@192.168.56.12")) {
                "HAS_RKE2"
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

    #[tokio::test]
    async fn vagrant_target_takes_the_control_plane_from_the_found_kubeconfig() {
        let dir = std::env::temp_dir().join(format!("cd-target-kube-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let env = dir.to_string_lossy().into_owned();
        let machines =
            [("master-1", "192.168.56.11"), ("node-2", "192.168.56.12")].map(|(name, ip)| {
                let mut m = Machine::new("virtualbox", name, name);
                m.orchestrator = Some("vagrant".into());
                m.environment = env.clone();
                m.state = "running".into();
                m.ips = vec![ip.into()];
                m
            });
        let target = build_target(&KubeconfigOnSecondRunner, &env, &machines)
            .await
            .unwrap();
        assert_eq!(target.control_plane.as_deref(), Some("node-2"));
        assert_eq!(target.kubeconfig_path, "/etc/rancher/rke2/rke2.yaml");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Guests answer the kubeconfig probe with the marker listed for their address.
    struct GuestMarkerRunner(&'static [(&'static str, &'static str)]);

    #[async_trait]
    impl CommandRunner for GuestMarkerRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            let marker = self.0.iter().find(|(ip, _)| {
                bin == "ssh" && args.iter().any(|a| a.ends_with(&format!("@{ip}")))
            });
            Ok(CommandOutput {
                stdout: marker.map_or("", |m| m.1).into(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    async fn marker_target(
        tag: &str,
        runner: &dyn CommandRunner,
        nodes: &[(&str, &str)],
    ) -> Target {
        let dir = std::env::temp_dir().join(format!("cd-target-{tag}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let env = dir.to_string_lossy().into_owned();
        let machines: Vec<Machine> = nodes
            .iter()
            .map(|(name, ip)| {
                let mut m = Machine::new("virtualbox", name, name);
                m.orchestrator = Some("vagrant".into());
                m.environment = env.clone();
                m.state = "running".into();
                m.ips = vec![ip.to_string()];
                m
            })
            .collect();
        let target = build_target(runner, &env, &machines).await.unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        target
    }

    #[tokio::test]
    async fn single_host_target_probes_the_guest_kubeconfig() {
        for (marker, path) in [
            ("HAS_RKE2", "/etc/rancher/rke2/rke2.yaml"),
            ("HAS_K0S", "/var/lib/k0s/pki/admin.conf"),
        ] {
            let markers = [("192.168.56.11", marker)].to_vec().leak();
            let target = marker_target(
                marker,
                &GuestMarkerRunner(markers),
                &[("node-1", "192.168.56.11")],
            )
            .await;
            assert_eq!(target.kubeconfig_path, path);
            assert_eq!(target.control_plane.as_deref(), Some("node-1"));
        }
    }

    #[tokio::test]
    async fn control_plane_name_wins_between_two_found_kubeconfigs() {
        let runner = GuestMarkerRunner(&[
            ("192.168.56.11", "HAS_KUBEADM"),
            ("192.168.56.12", "HAS_RKE2"),
        ]);
        let target = marker_target(
            "both",
            &runner,
            &[("node-1", "192.168.56.11"), ("master-1", "192.168.56.12")],
        )
        .await;
        assert_eq!(target.control_plane.as_deref(), Some("master-1"));
        assert_eq!(target.kubeconfig_path, "/etc/rancher/rke2/rke2.yaml");
    }

    #[tokio::test]
    async fn no_found_kubeconfig_leaves_the_name_rule_and_default_path() {
        let target = marker_target(
            "none",
            &GuestMarkerRunner(&[]),
            &[("node-1", "192.168.56.11"), ("master-1", "192.168.56.12")],
        )
        .await;
        assert_eq!(target.control_plane, None);
        assert_eq!(target.kubeconfig_path, "/etc/kubernetes/admin.conf");
        let mut profiles = vec![];
        apply(&mut profiles, &target, &|_| None).unwrap();
        let kubeconfig = profiles[0].kubeconfig.as_ref().unwrap();
        assert_eq!(kubeconfig.control_plane, "master-1");
    }

    /// The kubeconfig probe hits a changed host key once, or hangs.
    struct GuestProbeRunner {
        hangs: bool,
        ssh_calls: std::sync::atomic::AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for GuestProbeRunner {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            let mut out = CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            };
            if bin == "ssh" {
                let n = self
                    .ssh_calls
                    .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if self.hangs {
                    std::future::pending::<()>().await;
                }
                if n == 0 {
                    out.success = false;
                    out.stderr = "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!".into();
                } else {
                    out.stdout = "HAS_RKE2".into();
                }
            }
            Ok(out)
        }
    }

    #[tokio::test(start_paused = true)]
    async fn guest_kubeconfig_probe_prunes_a_changed_key_within_one_bound() {
        let host = Host {
            name: "n1".into(),
            address: "192.168.56.11".into(),
            port: 22,
            user: "vagrant".into(),
            identity_file: None,
            auth: AuthMode::Key,
        };
        let guest = crate::services::local_runtime::guest_kubeconfig_path;
        let stale = GuestProbeRunner {
            hangs: false,
            ssh_calls: Default::default(),
        };
        assert_eq!(
            guest(&stale, &host).await,
            Some("/etc/rancher/rke2/rke2.yaml")
        );
        let hung = GuestProbeRunner {
            hangs: true,
            ssh_calls: Default::default(),
        };
        let started = tokio::time::Instant::now();
        assert_eq!(guest(&hung, &host).await, None);
        assert_eq!(started.elapsed(), std::time::Duration::from_secs(10));
    }

    #[tokio::test]
    async fn vagrant_loopback_only_is_refused_with_actionable_error() {
        let runner = SshConfigRunner {
            ssh_config: NAT_CONFIG,
            ip_addr: "",
        };
        let err = target_for(&runner, &["127.0.0.1"]).await.unwrap_err();
        assert!(err.contains("has no reachable private IP"), "{err}");
    }

    #[tokio::test]
    async fn vagrant_target_probes_real_ip_instead_of_forwarded_loopback() {
        let runner = SshConfigRunner {
            ssh_config: NAT_CONFIG,
            ip_addr: IP_ADDR,
        };
        let target = target_for(&runner, &["127.0.0.1"]).await.unwrap();
        assert!(target.vagrant_project_dir.is_some());
        let source = target.local_runtime.as_ref().unwrap();
        assert!(source.is_safe() && source.instance.ends_with(&std::process::id().to_string()));
        let host = &target.hosts[0];
        assert_eq!(
            (host.address.as_str(), host.port, host.user.as_str()),
            ("192.168.56.11", 22, "ops")
        );
        assert_eq!(host.identity_file.as_deref(), Some("/keys/n1"));
    }

    #[tokio::test]
    async fn vagrant_target_prefers_private_inventory_ip_over_nat() {
        let runner = SshConfigRunner {
            ssh_config: NAT_CONFIG,
            ip_addr: "",
        };
        let target = target_for(&runner, &["10.0.2.15", "192.168.56.20"])
            .await
            .unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("192.168.56.20", 22)
        );
    }

    #[tokio::test]
    async fn vagrant_target_keeps_port_of_non_loopback_ssh_config() {
        let runner = SshConfigRunner {
            ssh_config: "Host n1\n  HostName 192.168.56.30\n  User ops\n  Port 2200\n",
            ip_addr: "",
        };
        let target = target_for(&runner, &["192.168.56.30"]).await.unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("192.168.56.30", 2200)
        );
    }

    const NAT_ADDR_CONFIG: &str =
        "Host n1\n  HostName 172.16.221.138\n  User ops\n  Port 22\n  IdentityFile \"/keys/n1\"\n";
    const VMWARE_IP_ADDR: &str = "1: lo    inet 127.0.0.1/8 scope host lo\n\
2: enp2s0    inet 172.16.221.135/24 brd 172.16.221.255 scope global dynamic enp2s0\n\
3: enp26s0    inet 192.168.56.21/24 brd 192.168.56.255 scope global enp26s0\n\
4: cilium_host    inet 10.244.0.157/32 scope global cilium_host\n";

    #[tokio::test]
    async fn vagrant_target_probes_private_ip_when_ssh_config_is_nat_address() {
        let runner = SshConfigRunner {
            ssh_config: NAT_ADDR_CONFIG,
            ip_addr: VMWARE_IP_ADDR,
        };
        let target = target_for_runtime(&runner, "vmware", &[]).await.unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("192.168.56.21", 22)
        );
    }

    #[tokio::test]
    async fn vagrant_target_falls_back_to_nat_ssh_config_when_probe_fails() {
        let runner = SshConfigRunner {
            ssh_config: NAT_ADDR_CONFIG,
            ip_addr: "",
        };
        let target = target_for_runtime(&runner, "vmware", &[]).await.unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("172.16.221.138", 22)
        );
    }

    #[tokio::test]
    async fn vagrant_target_probes_private_ip_through_forwarded_loopback_port() {
        let runner = SshConfigRunner {
            ssh_config: NAT_CONFIG,
            ip_addr: VMWARE_IP_ADDR,
        };
        let target = target_for(&runner, &["127.0.0.1"]).await.unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("192.168.56.21", 22)
        );
    }

    fn is_ip_probe(args: &[String]) -> bool {
        args.iter().any(|a| a == "ip -4 -o addr show")
    }

    /// First ssh probe fails with a changed host key; expects ssh-keygen pruning, then a retry.
    struct StaleKeyRunner {
        ssh_calls: std::sync::atomic::AtomicUsize,
        keygen_argv: std::sync::Mutex<Vec<Vec<String>>>,
    }

    #[async_trait]
    impl CommandRunner for StaleKeyRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            if bin == "ssh-keygen" {
                self.keygen_argv.lock().unwrap().push(args.to_vec());
            }
            Ok(CommandOutput {
                stdout: String::new(),
                stderr: String::new(),
                success: true,
            })
        }
        async fn run_bounded_with_env(
            &self,
            bin: &str,
            args: &[String],
            _env: &[(String, String)],
            _limits: CommandLimits,
        ) -> Result<CommandOutput, String> {
            if bin == "vagrant" {
                return Ok(CommandOutput {
                    stdout: NAT_ADDR_CONFIG.into(),
                    stderr: String::new(),
                    success: true,
                });
            }
            if !is_ip_probe(args) {
                return Ok(CommandOutput {
                    stdout: String::new(),
                    stderr: String::new(),
                    success: true,
                });
            }
            let n = self
                .ssh_calls
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(if n == 0 {
                CommandOutput {
                    stdout: String::new(),
                    stderr: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nOffending ED25519 key in /Users/x/.ssh/known_hosts:3\nHost key verification failed.\n".into(),
                    success: false,
                }
            } else {
                CommandOutput {
                    stdout: VMWARE_IP_ADDR.into(),
                    stderr: String::new(),
                    success: true,
                }
            })
        }
    }

    #[tokio::test]
    async fn vagrant_probe_retries_once_after_pruning_stale_host_key() {
        use std::sync::atomic::Ordering::SeqCst;
        let runner = StaleKeyRunner {
            ssh_calls: Default::default(),
            keygen_argv: Default::default(),
        };
        let target = target_for_runtime(&runner, "vmware", &[]).await.unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("192.168.56.21", 22)
        );
        assert_eq!(runner.ssh_calls.load(SeqCst), 2);
        let keygen = runner.keygen_argv.lock().unwrap();
        assert!(
            keygen
                .iter()
                .any(|a| a.ends_with(&["-R".into(), "172.16.221.138".into()])),
            "{keygen:?}"
        );
    }

    /// Counts ssh probe calls on top of `SshConfigRunner`.
    struct CountingRunner {
        inner: SshConfigRunner,
        ssh_calls: std::sync::atomic::AtomicUsize,
    }

    #[async_trait]
    impl CommandRunner for CountingRunner {
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            self.inner.run(bin, args).await
        }
        async fn run_bounded_with_env(
            &self,
            bin: &str,
            args: &[String],
            env: &[(String, String)],
            limits: CommandLimits,
        ) -> Result<CommandOutput, String> {
            if bin == "ssh" && is_ip_probe(args) {
                self.ssh_calls
                    .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            }
            self.inner
                .run_bounded_with_env(bin, args, env, limits)
                .await
        }
    }

    #[tokio::test]
    async fn non_vmware_reachable_ssh_config_skips_probe() {
        let runner = CountingRunner {
            inner: SshConfigRunner {
                ssh_config: NAT_ADDR_CONFIG,
                ip_addr: VMWARE_IP_ADDR,
            },
            ssh_calls: Default::default(),
        };
        let target = target_for_runtime(&runner, "virtualbox", &[])
            .await
            .unwrap();
        assert_eq!(
            (target.hosts[0].address.as_str(), target.hosts[0].port),
            ("172.16.221.138", 22)
        );
        assert_eq!(
            runner.ssh_calls.load(std::sync::atomic::Ordering::SeqCst),
            0
        );
    }

    #[tokio::test]
    async fn vmware_nat_ssh_config_still_probes() {
        let runner = CountingRunner {
            inner: SshConfigRunner {
                ssh_config: NAT_ADDR_CONFIG,
                ip_addr: VMWARE_IP_ADDR,
            },
            ssh_calls: Default::default(),
        };
        let target = target_for_runtime(&runner, "vmware", &[]).await.unwrap();
        assert_eq!(target.hosts[0].address, "192.168.56.21");
        assert_eq!(
            runner.ssh_calls.load(std::sync::atomic::Ordering::SeqCst),
            1
        );
    }
}
