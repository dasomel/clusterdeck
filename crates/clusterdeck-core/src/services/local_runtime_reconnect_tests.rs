use std::sync::Mutex;
use std::time::Duration;

use async_trait::async_trait;

use super::*;
use crate::services::config::{AuthMode, Host, LocalRuntimeSource, Profile};
use crate::services::process::CommandOutput;

fn ok(stdout: &str) -> Result<CommandOutput, String> {
    Ok(CommandOutput {
        stdout: stdout.into(),
        stderr: String::new(),
        success: true,
    })
}

/// Answers bounded commands only (the unbounded `run` fails, except `vagrant global-status`,
/// which its caller wraps in a timeout). `ssh: None` simulates a hung guest.
/// The `vagrant_*` fields and `ssh_port_with_kubeconfig` vary answers per machine.
#[derive(Default)]
struct Runner {
    lima_list: &'static str,
    vagrant_status: &'static str,
    ssh_config: &'static str,
    ssh: Option<&'static str>,
    /// `ssh-config` fails with this stderr for machines listed in `vagrant_failing` (all if empty).
    vagrant_stderr: Option<&'static str>,
    vagrant_failing: &'static [&'static str],
    /// What a failing `ssh-config` still printed.
    failing_stdout: &'static str,
    /// Commands run until their time limit, like a hung process under `SystemRunner`.
    vagrant_hangs: bool,
    ssh_hangs: bool,
    /// `(machine id, port)`: that machine's `ssh-config`, and the only guest with a kubeconfig.
    ssh_port_with_kubeconfig: Option<(&'static str, u16)>,
    calls: Mutex<Vec<(String, Vec<String>, Duration)>>,
}

impl Runner {
    fn ssh_calls(&self) -> usize {
        let calls = self.calls.lock().unwrap();
        calls.iter().filter(|c| c.0 == "ssh").count()
    }
}

#[async_trait]
impl CommandRunner for Runner {
    async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
        match (bin, args.first().map(String::as_str)) {
            ("vagrant", Some("global-status")) => ok(self.vagrant_status),
            _ => Err(format!("unbounded run: {bin}")),
        }
    }

    async fn run_bounded_with_env(
        &self,
        bin: &str,
        args: &[String],
        _env: &[(String, String)],
        limits: CommandLimits,
    ) -> Result<CommandOutput, String> {
        self.calls
            .lock()
            .unwrap()
            .push((bin.into(), args.to_vec(), limits.timeout));
        let target = args.get(1).map(String::as_str).unwrap_or("");
        if (bin == "vagrant" && self.vagrant_hangs) || (bin == "ssh" && self.ssh_hangs) {
            tokio::time::sleep(limits.timeout).await;
            return Err("command timed out".into());
        }
        match bin {
            "limactl" => ok(self.lima_list),
            "vagrant" => {
                let failing =
                    self.vagrant_failing.is_empty() || self.vagrant_failing.contains(&target);
                if let Some(stderr) = self.vagrant_stderr.filter(|_| failing) {
                    return Ok(CommandOutput {
                        stdout: self.failing_stdout.into(),
                        stderr: stderr.into(),
                        success: false,
                    });
                }
                match self.ssh_port_with_kubeconfig {
                    Some((id, port)) if id == target => ok(&self
                        .ssh_config
                        .replace("Port 2200", &format!("Port {port}"))),
                    _ => ok(self.ssh_config),
                }
            }
            "ssh" => match (self.ssh, self.ssh_port_with_kubeconfig) {
                (_, Some((_, port))) if args.contains(&port.to_string()) => ok("HAS_KUBEADM"),
                (_, Some(_)) => ok(""),
                (Some(out), None) => ok(out),
                (None, None) => Err("command timed out".into()),
            },
            _ => ok(""),
        }
    }

    async fn run_bounded(
        &self,
        bin: &str,
        args: &[String],
        limits: CommandLimits,
    ) -> Result<CommandOutput, String> {
        self.run_bounded_with_env(bin, args, &[], limits).await
    }
}

const LIMA_RUNNING: &str = r#"{"name":"k8s","status":"Running","sshAddress":"127.0.0.1","sshLocalPort":50326,"IdentityFile":"/k/user","config":{"user":{"name":"u"}}}"#;
const LIMA_STOPPED: &str =
    r#"{"name":"k8s","status":"Stopped","sshAddress":"127.0.0.1","sshLocalPort":50326}"#;
const LOOPBACK_CONFIG: &str =
    "Host m\n  HostName 127.0.0.1\n  User vagrant\n  Port 2200\n  IdentityFile /new/key\n";

#[tokio::test]
async fn hung_probes_are_bounded_and_discovery_still_returns() {
    let runner = Runner {
        lima_list: LIMA_RUNNING,
        vagrant_status: "---\nf4f4176 master-1 virtualbox running /nonexistent/hung\n",
        ssh_config: LOOPBACK_CONFIG,
        ..Runner::default()
    };
    let hosts = detect_local_hosts(&runner).await.unwrap();
    assert_eq!(hosts.len(), 2);
    assert!(hosts.iter().all(|h| h.kube_remote_path.is_none()));
    assert_eq!(runner.ssh_calls(), 2);
    let calls = runner.calls.lock().unwrap();
    assert!(calls.iter().all(|c| c.2 <= Duration::from_secs(10)));
}

#[tokio::test]
async fn lima_guest_kubeconfig_is_detected_only_on_a_running_vm() {
    let runner = Runner {
        lima_list: LIMA_RUNNING,
        ssh: Some("HAS_K3S"),
        ..Runner::default()
    };
    let hosts = detect_lima(&runner, true).await;
    assert_eq!(
        hosts[0].kube_remote_path.as_deref(),
        Some("/etc/rancher/k3s/k3s.yaml")
    );
    assert_eq!(hosts[0].kube_context.as_deref(), Some("lima-k8s"));

    let stopped = Runner {
        lima_list: LIMA_STOPPED,
        ssh: Some("HAS_K3S"),
        ..Runner::default()
    };
    assert_eq!(detect_lima(&stopped, true).await[0].kube_context, None);
    assert_eq!(stopped.ssh_calls(), 0);
}

#[tokio::test]
async fn vagrant_control_plane_is_server_or_the_first_machine() {
    for (status, expected) in [
        (
            "---\naaa1 agent-1 virtualbox running /nonexistent/a\nbbb2 server-1 virtualbox running /nonexistent/a\n",
            "server-1",
        ),
        (
            "---\naaa1 node-1 virtualbox running /nonexistent/b\nbbb2 node-2 virtualbox running /nonexistent/b\n",
            "node-1",
        ),
    ] {
        let runner = Runner {
            vagrant_status: status,
            ssh_config: LOOPBACK_CONFIG,
            ssh: Some("HAS_KUBEADM"),
            ..Runner::default()
        };
        let with_kube: Vec<_> = detect_vagrant(&runner)
            .await
            .into_iter()
            .filter(|h| h.kube_context.is_some())
            .map(|h| (h.host_name, h.kube_remote_path))
            .collect();
        assert_eq!(
            with_kube,
            vec![(expected.to_string(), Some("/etc/kubernetes/admin.conf".to_string()))]
        );
    }
}

struct Project(std::path::PathBuf);

impl Project {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("cd-reconnect-{tag}-{}", std::process::id()));
        std::fs::create_dir_all(dir.join(".vagrant/machines/m")).unwrap();
        std::fs::write(dir.join("Vagrantfile"), "").unwrap();
        // macOS temp dirs sit behind a symlink; profiles only accept the canonical form.
        Project(dir.canonicalize().unwrap())
    }

    fn profile(&self, host_name: &str) -> Profile {
        Profile {
            id: "v".into(),
            name: "v".into(),
            hosts: vec![Host {
                name: host_name.into(),
                address: "192.168.56.10".into(),
                port: 22,
                user: "vagrant".into(),
                identity_file: Some("/old/key".into()),
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: Default::default(),
            kubeconfig: None,
            host_mapping: Default::default(),
            approved_dns_zones: Vec::new(),
            trusted_cas: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            local_runtime: Some(LocalRuntimeSource {
                provider: LocalRuntimeProvider::Vagrant,
                instance: self.0.to_string_lossy().into_owned(),
            }),
        }
    }
}

impl Drop for Project {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[tokio::test]
async fn vagrant_refresh_updates_forwarded_endpoint_to_the_probed_private_ip() {
    let project = Project::new("probe");
    // Renamed host in a one-machine project still resolves.
    for name in ["m", "renamed"] {
        let runner = Runner {
            ssh_config: LOOPBACK_CONFIG,
            ssh: Some("3: eth1    inet 192.168.56.99/24 scope global eth1\n"),
            ..Runner::default()
        };
        let mut profile = project.profile(name);
        let outcome = refresh_local_runtime_endpoint_detailed(&runner, &mut profile).await;
        assert_eq!(outcome, EndpointRefresh::Updated);
        let host = &profile.hosts[0];
        assert_eq!((host.address.as_str(), host.port), ("192.168.56.99", 22));
        assert_eq!(host.identity_file.as_deref(), Some("/new/key"));
    }
}

#[tokio::test]
async fn vagrant_refresh_takes_a_new_port_and_never_persists_loopback() {
    let project = Project::new("port");
    let moved = Runner {
        ssh_config: "Host m\n  HostName 192.168.121.5\n  User vagrant\n  Port 2201\n",
        ..Runner::default()
    };
    let mut profile = project.profile("m");
    assert!(refresh_local_runtime_endpoint(&moved, &mut profile).await);
    assert_eq!(
        (profile.hosts[0].address.as_str(), profile.hosts[0].port),
        ("192.168.121.5", 2201)
    );

    let hung = Runner {
        ssh_config: LOOPBACK_CONFIG,
        ..Runner::default()
    };
    let mut profile = project.profile("m");
    assert!(!refresh_local_runtime_endpoint(&hung, &mut profile).await);
    assert_eq!(profile.hosts[0].address, "192.168.56.10");
    assert_eq!(profile.hosts[0].port, 22);
}

#[tokio::test]
async fn vagrant_refresh_runs_nothing_without_a_vagrantfile() {
    let project = Project::new("gone");
    std::fs::remove_file(project.0.join("Vagrantfile")).unwrap();
    let runner = Runner::default();
    assert!(!refresh_local_runtime_endpoint(&runner, &mut project.profile("m")).await);
    assert!(runner.calls.lock().unwrap().is_empty());
}

const NOT_READY: &str =
    "The provider for this Vagrant-managed machine is reporting that it\nis not yet ready for SSH.";

fn two_hosts(project: &Project, control_plane: &str) -> Profile {
    let mut profile = project.profile("m");
    let mut worker = profile.hosts[0].clone();
    worker.name = "w".into();
    profile.hosts.push(worker);
    profile.kubeconfig = Some(crate::services::config::KubeconfigSource {
        remote_path: "/etc/kubernetes/admin.conf".into(),
        control_plane: control_plane.into(),
        local_path: "~/.clusterdeck/kubeconfigs/v.yaml".into(),
        context: "v".into(),
    });
    profile
}

#[tokio::test]
async fn vagrant_refresh_runs_nothing_before_vagrant_up_or_through_a_symlink() {
    let project = Project::new("never-up");
    let link = project.0.with_extension("link");
    let _ = std::fs::remove_file(&link);
    std::os::unix::fs::symlink(&project.0, &link).unwrap();
    let runner = Runner::default();

    let mut linked = project.profile("m");
    linked.local_runtime.as_mut().unwrap().instance = link.to_string_lossy().into_owned();
    assert!(!refresh_local_runtime_endpoint(&runner, &mut linked).await);
    std::fs::remove_file(&link).unwrap();

    std::fs::remove_dir_all(project.0.join(".vagrant")).unwrap();
    assert!(!refresh_local_runtime_endpoint(&runner, &mut project.profile("m")).await);
    assert!(runner.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn vagrant_machine_that_is_not_ready_reports_not_running_with_a_start_hint() {
    let project = Project::new("off");
    let runner = Runner {
        vagrant_stderr: Some(NOT_READY),
        ..Runner::default()
    };
    let outcome = refresh_local_runtime_endpoint_detailed(&runner, &mut project.profile("m")).await;
    let EndpointRefresh::NotRunning(message) = outcome else {
        panic!("{outcome:?}");
    };
    assert!(message.contains("vagrant up m"), "{message}");
    assert_eq!(runner.ssh_calls(), 0);

    // Any other failure stays "no fresh data".
    let broken = Runner {
        vagrant_stderr: Some("Vagrant failed to initialize"),
        ..Runner::default()
    };
    assert_eq!(
        refresh_local_runtime_endpoint_detailed(&broken, &mut project.profile("m")).await,
        EndpointRefresh::Unchanged
    );
}

#[tokio::test]
async fn only_a_stopped_control_plane_blocks_a_multi_machine_profile() {
    let project = Project::new("multi");
    let runner = Runner {
        ssh_config: "Host m\n  HostName 192.168.121.5\n  User vagrant\n  Port 22\n",
        vagrant_stderr: Some(NOT_READY),
        vagrant_failing: &["w"],
        ..Runner::default()
    };
    let mut profile = two_hosts(&project, "m");
    assert_eq!(
        refresh_local_runtime_endpoint_detailed(&runner, &mut profile).await,
        EndpointRefresh::Updated
    );
    let outcome =
        refresh_local_runtime_endpoint_detailed(&runner, &mut two_hosts(&project, "w")).await;
    assert!(
        matches!(outcome, EndpointRefresh::NotRunning(_)),
        "{outcome:?}"
    );
}

fn vagrant_args(runner: &Runner) -> Vec<Vec<String>> {
    let calls = runner.calls.lock().unwrap();
    let vagrant = calls.iter().filter(|c| c.0 == "vagrant");
    vagrant.map(|c| c.1.clone()).collect()
}

const TWO_BLOCKS: &str = "Host m\n  HostName 192.168.121.5\n  User vagrant\n  Port 22\n\nHost w\n  HostName 192.168.121.6\n  User vagrant\n  Port 22\n";

#[tokio::test]
async fn multi_machine_refresh_runs_one_ssh_config_for_the_project() {
    let project = Project::new("batch");
    let runner = Runner {
        ssh_config: TWO_BLOCKS,
        ..Runner::default()
    };
    let mut profile = two_hosts(&project, "m");
    assert!(refresh_local_runtime_endpoint(&runner, &mut profile).await);
    assert_eq!(profile.hosts[0].address, "192.168.121.5");
    assert_eq!(profile.hosts[1].address, "192.168.121.6");
    assert_eq!(vagrant_args(&runner), vec![vec!["ssh-config"]]);
}

#[tokio::test]
async fn partial_project_output_asks_only_for_the_missing_hosts() {
    let project = Project::new("partial");
    let runner = Runner {
        vagrant_stderr: Some(NOT_READY),
        vagrant_failing: &["", "w"],
        failing_stdout: "Host m\n  HostName 192.168.121.5\n  User vagrant\n  Port 22\n",
        ..Runner::default()
    };
    // The project-wide call passes no machine, which the fake sees as "".
    let mut profile = two_hosts(&project, "w");
    let outcome = refresh_local_runtime_endpoint_detailed(&runner, &mut profile).await;
    let EndpointRefresh::NotRunning(message) = outcome else {
        panic!("{outcome:?}");
    };
    assert!(message.contains("vagrant up w"), "{message}");
    assert_eq!(profile.hosts[0].address, "192.168.121.5");
    assert_eq!(
        vagrant_args(&runner),
        vec![vec!["ssh-config"], vec!["ssh-config", "w"]]
    );
}

#[tokio::test]
async fn control_plane_matching_no_host_blocks_only_when_every_host_is_down() {
    let project = Project::new("ghost");
    let one_down = Runner {
        ssh_config: "Host m\n  HostName 192.168.121.5\n  User vagrant\n  Port 22\n",
        vagrant_stderr: Some(NOT_READY),
        vagrant_failing: &["w"],
        ..Runner::default()
    };
    let mut profile = two_hosts(&project, "ghost");
    assert_eq!(
        refresh_local_runtime_endpoint_detailed(&one_down, &mut profile).await,
        EndpointRefresh::Updated
    );

    let all_down = Runner {
        vagrant_stderr: Some(NOT_READY),
        ..Runner::default()
    };
    let outcome =
        refresh_local_runtime_endpoint_detailed(&all_down, &mut two_hosts(&project, "ghost")).await;
    assert!(
        matches!(outcome, EndpointRefresh::NotRunning(_)),
        "{outcome:?}"
    );
}

#[tokio::test]
async fn renamed_host_falls_back_to_the_only_machine() {
    let project = Project::new("renamed");
    let runner = Runner {
        ssh_config: "Host m\n  HostName 192.168.121.5\n  User vagrant\n  Port 22\n",
        vagrant_stderr: Some("The machine with the name 'renamed' was not found"),
        vagrant_failing: &["renamed"],
        ..Runner::default()
    };
    let mut profile = project.profile("renamed");
    assert!(refresh_local_runtime_endpoint(&runner, &mut profile).await);
    assert_eq!(profile.hosts[0].address, "192.168.121.5");
}

#[tokio::test(start_paused = true)]
async fn hung_vagrant_refresh_finishes_well_inside_the_connect_timeout() {
    let project = Project::new("budget");
    let started = tokio::time::Instant::now();
    let hung_vagrant = Runner {
        vagrant_hangs: true,
        ..Runner::default()
    };
    // A renamed host must not add a second hung call.
    refresh_local_runtime_endpoint(&hung_vagrant, &mut project.profile("renamed")).await;
    assert_eq!(hung_vagrant.calls.lock().unwrap().len(), 1);
    assert_eq!(started.elapsed(), Duration::from_secs(8));

    // Several machines: the project-wide call, then the unreported hosts concurrently.
    let started = tokio::time::Instant::now();
    refresh_local_runtime_endpoint(&hung_vagrant, &mut two_hosts(&project, "m")).await;
    assert_eq!(started.elapsed(), Duration::from_secs(16));

    // Two machines run concurrently; a hung probe is cut off at its own budget.
    let started = tokio::time::Instant::now();
    let hung_guest = Runner {
        ssh_config: LOOPBACK_CONFIG,
        ssh_hangs: true,
        ..Runner::default()
    };
    refresh_local_runtime_endpoint(&hung_guest, &mut two_hosts(&project, "m")).await;
    assert_eq!(started.elapsed(), Duration::from_secs(6));
    assert!(VAGRANT_SSH_CONFIG_TIMEOUT * 2 + VAGRANT_PROBE_TIMEOUT <= Duration::from_secs(25));
}

#[tokio::test]
async fn vagrant_refresh_prefers_the_static_ip_over_the_probe_like_inventory() {
    let project = Project::new("static");
    std::fs::write(project.0.join(".env"), "M_IP=192.168.56.42\n").unwrap();
    let runner = Runner {
        ssh_config: LOOPBACK_CONFIG,
        ssh: Some("3: eth1    inet 192.168.56.99/24 scope global eth1\n"),
        ..Runner::default()
    };
    let mut profile = project.profile("m");
    assert!(refresh_local_runtime_endpoint(&runner, &mut profile).await);
    assert_eq!(profile.hosts[0].address, "192.168.56.42");
    assert_eq!(runner.ssh_calls(), 0);
}

#[tokio::test]
async fn kubeconfig_location_wins_over_the_machine_name() {
    let runner = Runner {
        vagrant_status: "---\naaa1 master-1 virtualbox running /nonexistent/c\nbbb2 node-2 virtualbox running /nonexistent/c\n",
        ssh_config: LOOPBACK_CONFIG,
        ssh_port_with_kubeconfig: Some(("bbb2", 2299)),
        ..Runner::default()
    };
    let with_kube: Vec<_> = detect_vagrant(&runner)
        .await
        .into_iter()
        .filter(|h| h.kube_context.is_some())
        .map(|h| h.host_name)
        .collect();
    assert_eq!(with_kube, vec!["node-2"]);
}

#[test]
fn control_plane_names_ignore_case_and_unrelated_servers() {
    for name in [
        "Master-1",
        "k8s-CONTROL",
        "controlplane",
        "cp1",
        "lab-cp",
        "server",
        "k3s-server-1",
        "Server2",
    ] {
        assert!(is_control_plane_name(name), "{name}");
    }
    for name in [
        "nfs-server",
        "db_server",
        "worker-1",
        "tcp-proxy",
        "observer",
    ] {
        assert!(!is_control_plane_name(name), "{name}");
    }
}

#[tokio::test]
async fn unsafe_machine_name_in_the_project_listing_is_ignored() {
    let project = Project::new("unsafe-listed");
    let runner = Runner {
        ssh_config: "Host ../w\n  HostName 192.168.121.9\n  User vagrant\n  Port 22\n",
        ..Runner::default()
    };
    let mut profile = two_hosts(&project, "m");
    profile.hosts[1].name = "../w".into();
    let before = profile.hosts[1].address.clone();
    refresh_local_runtime_endpoint(&runner, &mut profile).await;
    assert_eq!(profile.hosts[1].address, before);
}

/// The project-wide `ssh-config` and the guest probe hang; each per-host call answers with a
/// loopback forward just before its limit.
struct SlowestRunner;

#[async_trait]
impl CommandRunner for SlowestRunner {
    async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
        Err(format!("unbounded run: {bin}"))
    }

    async fn run_bounded_with_env(
        &self,
        bin: &str,
        args: &[String],
        _env: &[(String, String)],
        limits: CommandLimits,
    ) -> Result<CommandOutput, String> {
        if bin == "vagrant" && args.len() == 2 {
            tokio::time::sleep(limits.timeout - Duration::from_millis(1)).await;
            return ok(LOOPBACK_CONFIG);
        }
        tokio::time::sleep(limits.timeout).await;
        Err("command timed out".into())
    }
}

#[tokio::test(start_paused = true)]
async fn all_hung_multi_machine_refresh_stays_within_22s() {
    let project = Project::new("slowest");
    let started = tokio::time::Instant::now();
    refresh_local_runtime_endpoint(&SlowestRunner, &mut two_hosts(&project, "m")).await;
    let elapsed = started.elapsed();
    assert!(elapsed > Duration::from_secs(21), "{elapsed:?}");
    assert!(elapsed <= Duration::from_secs(22), "{elapsed:?}");
}
