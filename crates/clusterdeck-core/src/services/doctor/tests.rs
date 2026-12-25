use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use super::*;
use crate::services::config::{
    Bastion, BootstrapPolicy, Host, KubeconfigSource, LocalRuntimeSource,
};
use crate::services::local_dns::agent::AgentPaths;
use crate::services::tunnel::SystemPortProbe;

/// Scripted outputs per binary; anything unscripted is "not installed".
#[derive(Default)]
struct Fake {
    outputs: Vec<(&'static str, bool, String, String)>,
    calls: Mutex<Vec<String>>,
    /// `VAGRANT_CWD` of each env call, and whether it was an empty directory at that moment.
    cwds: Mutex<Vec<(String, bool)>>,
}

impl Fake {
    fn on(mut self, bin: &'static str, success: bool, stdout: &str, stderr: &str) -> Self {
        self.outputs
            .push((bin, success, stdout.to_string(), stderr.to_string()));
        self
    }

    fn called(&self, bin: &str) -> bool {
        self.calls.lock().unwrap().iter().any(|c| c == bin)
    }
}

#[async_trait]
impl CommandRunner for Fake {
    async fn run_with_env(
        &self,
        bin: &str,
        args: &[String],
        env: &[(String, String)],
    ) -> Result<CommandOutput, String> {
        for (_, dir) in env.iter().filter(|(k, _)| k == "VAGRANT_CWD") {
            let empty = std::fs::read_dir(dir).is_ok_and(|mut d| d.next().is_none());
            self.cwds.lock().unwrap().push((dir.clone(), empty));
        }
        self.run(bin, args).await
    }

    async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
        self.calls.lock().unwrap().push(bin.to_string());
        // `colima ssh-config` is told apart from `colima list`.
        let key = match args.first().map(String::as_str) {
            Some("ssh-config") => "colima-ssh-config",
            _ => bin,
        };
        self.outputs
            .iter()
            .find(|o| o.0 == key)
            .map(|o| CommandOutput {
                success: o.1,
                stdout: o.2.clone(),
                stderr: o.3.clone(),
            })
            .ok_or_else(|| format!("'{bin}' executable not found"))
    }
}

struct Env {
    root: PathBuf,
    paths: ClusterDeckPaths,
    tunnels: TunnelManager,
    ssh_config: PathBuf,
    hosts: PathBuf,
}

impl Env {
    fn new(tag: &str) -> Self {
        let root = std::env::temp_dir().join(format!("cd-doctor-{tag}-{}", std::process::id()));
        std::fs::remove_dir_all(&root).ok();
        std::fs::create_dir_all(root.join("resolver")).unwrap();
        let paths = ClusterDeckPaths::at(root.join("base"));
        paths.ensure_dirs().unwrap();
        Self {
            ssh_config: root.join("ssh_config"),
            hosts: root.join("hosts"),
            tunnels: TunnelManager::new(Arc::new(SystemPortProbe)),
            paths,
            root,
        }
    }

    fn deps<'a>(&'a self, runner: &'a Fake) -> DoctorDeps<'a> {
        DoctorDeps {
            runner,
            paths: &self.paths,
            tunnels: &self.tunnels,
            ssh_config_path: &self.ssh_config,
            hosts_path: &self.hosts,
            dns: None,
        }
    }

    fn write_aliases(&self, profile: &Profile) {
        ssh_config::write_profile_config(&self.paths, profile).unwrap();
        ssh_config::ensure_ssh_include(&self.ssh_config, &self.paths).unwrap();
    }

    fn write_kubeconfig(&self, profile: &Profile, server: &str, token: &str) {
        let yaml = format!(
            "clusters:\n- name: c\n  cluster:\n    server: {server}\ncontexts:\n- name: c\n  \
             context:\n    cluster: c\n    user: c\ncurrent-context: c\nusers:\n- name: c\n  \
             user:\n    token: {token}\n"
        );
        std::fs::write(self.paths.kubeconfig_file(&profile.id), yaml).unwrap();
    }
}

impl Drop for Env {
    fn drop(&mut self) {
        std::fs::remove_dir_all(&self.root).ok();
    }
}

fn profile() -> Profile {
    Profile {
        id: "lab".into(),
        name: "Lab".into(),
        hosts: vec![Host {
            name: "cp1".into(),
            address: "192.0.2.10".into(),
            port: 22,
            user: "root".into(),
            identity_file: None,
            auth: AuthMode::Key,
        }],
        bastion: None,
        bootstrap: BootstrapPolicy::default(),
        kubeconfig: Some(KubeconfigSource {
            control_plane: "cp1".into(),
            remote_path: "/etc/kubernetes/admin.conf".into(),
            local_path: String::new(),
            context: "c".into(),
        }),
        host_mapping: HostMapping::Off,
        approved_dns_zones: Vec::new(),
        gateway_address: None,
        sso_username_template: None,
        trusted_cas: Vec::new(),
        local_runtime: None,
    }
}

fn actions(h: &DoctorHop) -> Vec<FixAction> {
    h.fixes.iter().map(|f| f.action).collect()
}

fn colima_profile() -> Profile {
    let mut p = profile();
    p.local_runtime = Some(LocalRuntimeSource {
        provider: LocalRuntimeProvider::Colima,
        instance: "default".into(),
    });
    p
}

#[tokio::test]
async fn vm_hop_maps_remote_stopped_drifted_and_unchanged() {
    let env = Env::new("vm");
    let fake = Fake::default();
    let remote = check_vm(&env.deps(&fake), &profile()).await;
    assert_eq!(remote.status, HopStatus::Skipped);

    let stopped = Fake::default().on(
        "colima",
        true,
        r#"{"name":"default","status":"Stopped"}"#,
        "",
    );
    let down = check_vm(&env.deps(&stopped), &colima_profile()).await;
    assert_eq!(down.status, HopStatus::Fail);
    assert_eq!(actions(&down), [FixAction::StartVm]);
    assert!(down.fixes[0].confirm);

    let running = Fake::default()
        .on(
            "colima",
            true,
            r#"{"name":"default","status":"Running"}"#,
            "",
        )
        .on(
            "colima-ssh-config",
            true,
            "Host colima\n  HostName 127.0.0.1\n  Port 50022\n  User root\n  IdentityFile /tmp/k\n",
            "",
        );
    let drifted = check_vm(&env.deps(&running), &colima_profile()).await;
    assert_eq!(drifted.status, HopStatus::Warn);
    assert_eq!(actions(&drifted), [FixAction::Connect]);

    let mut current = colima_profile();
    current.hosts[0].address = "127.0.0.1".into();
    current.hosts[0].port = 50022;
    current.hosts[0].identity_file = Some("/tmp/k".into());
    let same = check_vm(&env.deps(&running), &current).await;
    assert_eq!(same.status, HopStatus::Ok);

    current.hosts[0].identity_file = Some("/tmp/old".into());
    let rekeyed = check_vm(&env.deps(&running), &current).await;
    assert_eq!(rekeyed.status, HopStatus::Ok);
    assert!(rekeyed.fixes.is_empty());
}

#[tokio::test]
async fn ssh_hop_maps_ok_alias_missing_auth_failure_and_unreachable() {
    let env = Env::new("ssh");
    let p = profile();
    let up = Fake::default().on("ssh", true, "", "");
    let missing = check_ssh(&env.deps(&up), &p, false).await;
    assert_eq!(missing.status, HopStatus::Warn);
    assert_eq!(actions(&missing), [FixAction::GenerateAliases]);

    env.write_aliases(&p);
    let ok = check_ssh(&env.deps(&up), &p, false).await;
    assert_eq!(ok.status, HopStatus::Ok);
    assert!(ok.fixes.is_empty());

    let denied = Fake::default().on(
        "ssh",
        false,
        "",
        "root@192.0.2.10: Permission denied (publickey).",
    );
    let auth = check_ssh(&env.deps(&denied), &p, false).await;
    assert_eq!(auth.status, HopStatus::Fail);
    assert_eq!(actions(&auth), [FixAction::Bootstrap]);

    let refused = Fake::default().on("ssh", false, "", "Connection refused");
    let down = check_ssh(&env.deps(&refused), &p, false).await;
    assert_eq!(down.status, HopStatus::Fail);
    assert_eq!(actions(&down), [FixAction::Connect]);

    let skipped = check_ssh(&env.deps(&up), &p, true).await;
    assert_eq!(skipped.status, HopStatus::Skipped);
}

#[tokio::test]
async fn ssh_hop_skips_password_hosts_without_probing() {
    let env = Env::new("ssh-pwd");
    let mut p = profile();
    p.hosts[0].auth = AuthMode::Password;
    env.write_aliases(&p);
    let fake = Fake::default();
    let h = check_ssh(&env.deps(&fake), &p, false).await;
    assert_eq!(h.status, HopStatus::Skipped);
    assert!(!fake.called("ssh"));
}

#[test]
fn kubeconfig_hop_maps_unconfigured_missing_invalid_and_bad_control_plane() {
    let env = Env::new("kube");
    let fake = Fake::default();
    let deps = env.deps(&fake);
    let mut p = profile();

    let missing = check_kubeconfig(&deps, &p);
    assert_eq!(missing.status, HopStatus::Fail);
    assert_eq!(actions(&missing), [FixAction::FetchKubeconfig]);

    std::fs::write(env.paths.kubeconfig_file("lab"), "nonsense: true").unwrap();
    let invalid = check_kubeconfig(&deps, &p);
    assert_eq!(invalid.status, HopStatus::Fail);
    assert_eq!(actions(&invalid), [FixAction::FetchKubeconfig]);

    env.write_kubeconfig(&p, "https://192.0.2.10:6443", "secret-token");
    let ok = check_kubeconfig(&deps, &p);
    assert_eq!(ok.status, HopStatus::Ok);
    assert!(!serde_json::to_string(&ok).unwrap().contains("secret-token"));

    p.kubeconfig.as_mut().unwrap().control_plane = "gone".into();
    let bad = check_kubeconfig(&deps, &p);
    assert_eq!(bad.status, HopStatus::Fail);
    assert!(bad.fixes.is_empty());

    p.kubeconfig = None;
    assert_eq!(check_kubeconfig(&deps, &p).status, HopStatus::Skipped);
}

#[tokio::test]
async fn api_hop_maps_ok_lnp_failure_and_skips() {
    let env = Env::new("api");
    let p = profile();
    env.write_kubeconfig(&p, "https://192.0.2.10:6443", "t");
    let kube_ok = hop(HopName::Kubeconfig, HopStatus::Ok, "");
    let nodes = r#"{"items":[{}]}"#;

    let up = Fake::default().on("kubectl", true, nodes, "");
    let ok = check_api(&env.deps(&up), &p, &kube_ok, false).await;
    assert_eq!(ok.status, HopStatus::Ok);

    let lnp = Fake::default()
        .on("kubectl", false, "", "dial tcp: connect: no route to host")
        .on("curl", true, nodes, "");
    let blocked = check_api(&env.deps(&lnp), &p, &kube_ok, false).await;
    assert_eq!(blocked.status, HopStatus::Warn);
    assert_eq!(actions(&blocked), [FixAction::OpenLocalNetworkSettings]);

    let curl_only = Fake::default().on("curl", true, nodes, "");
    let no_kubectl = check_api(&env.deps(&curl_only), &p, &kube_ok, false).await;
    assert_eq!(no_kubectl.status, HopStatus::Ok);

    let denied = Fake::default()
        .on("kubectl", false, "", "error: Unauthorized")
        .on("curl", false, "", "401");
    let failed = check_api(&env.deps(&denied), &p, &kube_ok, false).await;
    assert_eq!(failed.status, HopStatus::Fail);
    assert_eq!(
        actions(&failed),
        [FixAction::Connect, FixAction::FetchKubeconfig]
    );

    let kube_bad = hop(HopName::Kubeconfig, HopStatus::Fail, "");
    let skipped = check_api(&env.deps(&up), &p, &kube_bad, false).await;
    assert_eq!(skipped.status, HopStatus::Skipped);
    let vm_down = check_api(&env.deps(&up), &p, &kube_ok, true).await;
    assert_eq!(vm_down.status, HopStatus::Skipped);
}

#[tokio::test]
async fn api_hop_does_not_start_a_missing_tunnel() {
    let env = Env::new("api-tunnel");
    let mut p = profile();
    p.bastion = Some(Bastion {
        name: "b".into(),
        address: "198.51.100.1".into(),
        port: 22,
        user: "u".into(),
        identity_file: None,
    });
    env.write_kubeconfig(&p, "https://127.0.0.1:16443", "t");
    let fake = Fake::default();
    let kube_ok = hop(HopName::Kubeconfig, HopStatus::Ok, "");
    let h = check_api(&env.deps(&fake), &p, &kube_ok, false).await;
    assert_eq!(h.status, HopStatus::Fail);
    assert_eq!(actions(&h), [FixAction::Connect]);
    assert!(fake.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn dns_hop_maps_off_and_hosts_block_states() {
    let env = Env::new("dns-hosts");
    let fake = Fake::default();
    let mut p = profile();
    let off = check_dns(&env.deps(&fake), &p).await;
    assert_eq!(off.status, HopStatus::Skipped);

    p.host_mapping = HostMapping::Hosts;
    std::fs::write(&env.hosts, "127.0.0.1 localhost\n").unwrap();
    let absent = check_dns(&env.deps(&fake), &p).await;
    assert_eq!(absent.status, HopStatus::Fail);
    assert_eq!(actions(&absent), [FixAction::SyncHosts]);

    std::fs::write(
        &env.hosts,
        "# >>> ClusterDeck BEGIN (profile: lab) >>>\n192.0.2.10 a.lab.internal\n\
         # <<< ClusterDeck END (profile: lab) <<<\n",
    )
    .unwrap();
    let present = check_dns(&env.deps(&fake), &p).await;
    assert_eq!(present.status, HopStatus::Ok);
}

#[tokio::test]
async fn dns_hop_local_dns_requires_agent_and_resolver_files() {
    let env = Env::new("dns-local");
    let agent = AgentPaths::new(&env.root);
    let resolver_dir = env.root.join("resolver");
    let fake = Fake::default();
    let dns = ManagerEnv::new(&fake, &agent, &resolver_dir, &agent.binary, 15353);
    let mut deps = env.deps(&fake);
    deps.dns = Some(&dns);
    let mut p = profile();
    p.host_mapping = HostMapping::LocalDns;

    let unapproved = check_dns(&deps, &p).await;
    assert_eq!(unapproved.status, HopStatus::Warn);
    assert_eq!(actions(&unapproved), [FixAction::ApproveDns]);

    p.approved_dns_zones = vec!["a.lab.internal".into()];
    let down = check_dns(&deps, &p).await;
    assert_eq!(down.status, HopStatus::Fail);
    assert_eq!(actions(&down), [FixAction::ApproveDns]);
    let detail = down.detail.unwrap();
    assert!(detail.contains("not serving"));
    assert!(detail.contains("a.lab.internal"));
}

#[tokio::test]
async fn diagnose_reports_five_hops_and_writes_nothing() {
    let env = Env::new("all");
    let p = profile();
    let fake = Fake::default().on("ssh", true, "", "");
    let report = diagnose(&env.deps(&fake), &p).await;
    let names: Vec<_> = report.hops.iter().map(|h| h.hop).collect();
    assert_eq!(
        names,
        [
            HopName::Vm,
            HopName::Ssh,
            HopName::Kubeconfig,
            HopName::Api,
            HopName::Dns
        ]
    );
    assert!(!env.paths.profiles_file().exists());
    assert!(!env.paths.state_file().exists());
    assert!(!env.paths.ssh_conf("lab").exists());
    assert!(!env.ssh_config.exists());
    assert!(!env.hosts.exists());
}

#[test]
fn report_json_keys_match_the_contract() {
    let report = DoctorReport {
        profile_id: "lab".into(),
        generated_at: "2026-01-01T00:00:00Z".into(),
        hops: vec![hop(HopName::Vm, HopStatus::Fail, "s").fix(FixAction::StartVm)],
    };
    let v = serde_json::to_value(&report).unwrap();
    assert_eq!(
        v,
        serde_json::json!({
            "profile_id": "lab",
            "generated_at": "2026-01-01T00:00:00Z",
            "hops": [{
                "hop": "vm",
                "status": "fail",
                "summary": "s",
                "detail": null,
                "fixes": [{"action": "start_vm", "label": "Start VM", "confirm": true}]
            }]
        })
    );
    let back: DoctorReport = serde_json::from_value(v).unwrap();
    assert_eq!(back.hops[0].fixes[0].action, FixAction::StartVm);

    let ids: Vec<_> = [
        FixAction::Connect,
        FixAction::StartVm,
        FixAction::GenerateAliases,
        FixAction::FetchKubeconfig,
        FixAction::RescanEndpoints,
        FixAction::SyncHosts,
        FixAction::ApproveDns,
        FixAction::Bootstrap,
        FixAction::OpenLocalNetworkSettings,
    ]
    .iter()
    .map(|a| serde_json::to_value(a).unwrap())
    .collect();
    assert_eq!(
        ids,
        [
            "connect",
            "start_vm",
            "generate_aliases",
            "fetch_kubeconfig",
            "rescan_endpoints",
            "sync_hosts",
            "approve_dns",
            "bootstrap",
            "open_local_network_settings"
        ]
    );
}

/// Never answers for `192.0.2.11`.
struct HangsOne;

#[async_trait]
impl CommandRunner for HangsOne {
    async fn run(&self, _bin: &str, args: &[String]) -> Result<CommandOutput, String> {
        if args.iter().any(|a| a.ends_with("@192.0.2.11")) {
            std::future::pending::<()>().await;
        }
        Ok(CommandOutput {
            success: true,
            stdout: String::new(),
            stderr: String::new(),
        })
    }
}

#[tokio::test(start_paused = true)]
async fn ssh_hop_times_out_per_host_and_keeps_the_other_findings() {
    let env = Env::new("ssh-hang");
    let mut p = profile();
    let mut hung = p.hosts[0].clone();
    hung.name = "w1".into();
    hung.address = "192.0.2.11".into();
    p.hosts.push(hung);
    // Behind a bastion the probe's own limit (30s) is longer than the hop's per-host one.
    p.bastion = Some(Bastion {
        name: "b".into(),
        address: "198.51.100.1".into(),
        port: 22,
        user: "u".into(),
        identity_file: None,
    });
    let fake = Fake::default();
    let mut deps = env.deps(&fake);
    deps.runner = &HangsOne;

    let report = diagnose(&deps, &p).await;
    let h = &report.hops[1];
    assert_eq!(h.status, HopStatus::Warn);
    let detail = h.detail.as_deref().unwrap();
    assert!(detail.contains("cp1: reachable"), "{detail}");
    assert!(detail.contains("w1: timed out after 29s"), "{detail}");
    assert!(detail.contains("SSH alias config is missing"), "{detail}");
    assert_eq!(actions(h), [FixAction::Connect, FixAction::GenerateAliases]);
}

#[tokio::test(start_paused = true)]
async fn bounded_turns_a_hung_check_into_a_warning() {
    let h = bounded(HopName::Dns, DNS_TIMEOUT, std::future::pending()).await;
    assert_eq!(h.status, HopStatus::Warn);
    assert_eq!(h.summary, "Check timed out after 10s");
}

#[tokio::test]
async fn api_hop_detail_never_carries_the_token() {
    let env = Env::new("api-token");
    let p = profile();
    env.write_kubeconfig(&p, "https://192.0.2.10:6443", "secret-token");
    let fake = Fake::default()
        .on("kubectl", false, "", "error: Unauthorized")
        .on("curl", false, "", "401 Unauthorized");
    let report = diagnose(&env.deps(&fake), &p).await;
    assert_eq!(report.hops[3].status, HopStatus::Fail);
    assert!(report.hops[3]
        .detail
        .as_deref()
        .unwrap()
        .contains("Unauthorized"));
    assert!(!serde_json::to_string(&report)
        .unwrap()
        .contains("secret-token"));
}

#[test]
fn uses_tunnel_follows_the_current_context() {
    let env = Env::new("tunnel-ctx");
    let path = env.root.join("kc");
    let yaml = |current: &str| {
        format!(
            "current-context: {current}\nclusters:\n- name: direct\n  cluster:\n    server: \
             https://192.0.2.10:6443\n- name: tunneled\n  cluster:\n    server: \
             https://127.0.0.1:16443\ncontexts:\n- name: d\n  context:\n    cluster: direct\n    \
             user: u\n- name: t\n  context:\n    cluster: tunneled\n    user: u\nusers:\n- name: u\n"
        )
    };
    std::fs::write(&path, yaml("t")).unwrap();
    assert!(uses_tunnel(&path));
    std::fs::write(&path, yaml("d")).unwrap();
    assert!(!uses_tunnel(&path));
}

#[tokio::test]
async fn bounded_runner_forwards_env() {
    struct EnvOnly;
    #[async_trait]
    impl CommandRunner for EnvOnly {
        async fn run(&self, _bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            Err("env was dropped".to_string())
        }
        async fn run_with_env(
            &self,
            _bin: &str,
            _args: &[String],
            env: &[(String, String)],
        ) -> Result<CommandOutput, String> {
            Ok(CommandOutput {
                success: true,
                stdout: env[0].1.clone(),
                stderr: String::new(),
            })
        }
    }
    let env = vec![("K".to_string(), "v".to_string())];
    let runner = BoundedRunner(&EnvOnly);
    let direct = runner.run_with_env("x", &[], &env).await.unwrap();
    assert_eq!(direct.stdout, "v");
    let limited = runner
        .run_bounded_with_env("x", &[], &env, CommandLimits::default())
        .await
        .unwrap();
    assert_eq!(limited.stdout, "v");
}

#[tokio::test]
async fn vm_hop_hints_at_a_stopped_vagrant_machine_for_an_unbound_profile() {
    let env = Env::new("unbound-vagrant");
    let project = env.root.join("kube");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::write(
        project.join("Vagrantfile"),
        "Vagrant.configure(\"2\") do |config|\n  config.vm.define \"cp\" do |cp|\n    \
         cp.vm.network \"private_network\", ip: \"10.0.0.10\"\n  end\nend\n",
    )
    .unwrap();
    let status = |state: &str| {
        let table = format!(
            "id name provider state directory\n----\nabc1234 cp virtualbox {state} {}\n",
            project.display()
        );
        Fake::default().on("vagrant", true, &table, "")
    };

    let mut local = profile();
    local.hosts[0].address = "10.0.0.10".into();

    let stopped = status("poweroff");
    let down = check_vm(&env.deps(&stopped), &local).await;
    assert_eq!(down.status, HopStatus::Warn);
    assert_eq!(down.summary, "Vagrant machine kube/cp is not running");
    assert!(down.detail.unwrap().contains("Re-detect this cluster"));
    assert!(down.fixes.is_empty());

    let up = status("running");
    let running = check_vm(&env.deps(&up), &local).await;
    assert_eq!(running.status, HopStatus::Skipped);

    let mut elsewhere = profile();
    elsewhere.hosts[0].address = "10.0.0.99".into();
    let unmatched = check_vm(&env.deps(&stopped), &elsewhere).await;
    assert_eq!(unmatched.status, HopStatus::Skipped);

    let cwds = stopped.cwds.lock().unwrap().clone();
    assert!(
        !cwds.is_empty() && cwds.iter().all(|(_, empty)| *empty),
        "{cwds:?}"
    );

    // No RFC1918 host: `vagrant` is not run at all.
    let unused = status("poweroff");
    let public = check_vm(&env.deps(&unused), &profile()).await;
    assert_eq!(public.status, HopStatus::Skipped);
    assert!(!unused.called("vagrant"));
}

#[tokio::test]
async fn vm_hop_offers_start_vm_for_a_stopped_vagrant_profile() {
    let env = Env::new("vagrant-down");
    let project = env.root.join("kube");
    std::fs::create_dir_all(project.join(".vagrant/machines")).unwrap();
    std::fs::write(project.join("Vagrantfile"), "").unwrap();
    let mut p = profile();
    p.local_runtime = Some(LocalRuntimeSource {
        provider: LocalRuntimeProvider::Vagrant,
        instance: std::fs::canonicalize(&project)
            .unwrap()
            .display()
            .to_string(),
    });
    // `Fake` keys every `ssh-config` call, Vagrant's included, by this name.
    let fake = Fake::default().on(
        "colima-ssh-config",
        false,
        "",
        "The provider reports that the machine is not yet ready for SSH.",
    );
    let down = check_vm(&env.deps(&fake), &p).await;
    assert_eq!(down.status, HopStatus::Fail, "{down:?}");
    assert_eq!(actions(&down), [FixAction::StartVm]);
}
