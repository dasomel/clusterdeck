use std::collections::HashMap;
use std::path::{Path, PathBuf};

use crate::services::inventory::details::{self, parse_vmx};
use crate::services::inventory::model::Machine;
use crate::services::inventory::run_command;
use crate::services::process::{CommandLimits, CommandRunner};
use crate::services::validate;

/// SSH endpoint reported by `vagrant ssh-config`. Every field has passed validate.rs, so it may
/// flow into a Profile (and from there into SSH argv / ssh config) without a further check.
#[derive(Debug, Clone, PartialEq)]
pub struct VagrantSsh {
    pub address: String,
    pub port: u16,
    pub user: String,
    pub identity_file: Option<String>,
}

pub fn find_vmx(dir: &Path) -> Option<String> {
    std::fs::read_dir(dir)
        .ok()?
        .filter_map(Result::ok)
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|x| x == "vmx"))
        .map(|p| {
            std::fs::canonicalize(&p)
                .unwrap_or(p)
                .to_string_lossy()
                .into_owned()
        })
}

/// Canonical form of `id` when it is an absolute `.vmx` file located inside `machine_dir`.
fn contained_vmx(machine_dir: &Path, id: &str) -> Option<String> {
    let p = Path::new(id);
    if !p.is_absolute()
        || p.extension().is_none_or(|x| x != "vmx")
        || id.chars().any(char::is_control)
    {
        return None;
    }
    let real = std::fs::canonicalize(p).ok()?;
    let root = std::fs::canonicalize(machine_dir).ok()?;
    (real.is_file() && real.starts_with(&root)).then(|| real.to_string_lossy().into_owned())
}

/// Absolute, no `..`, no control characters: the only shape of project dir we hand to the
/// filesystem or to `VAGRANT_CWD`. Existence is checked separately (a vanished project is
/// reported "stale", not dropped).
fn is_plain_project_dir(dir: &Path) -> bool {
    dir.is_absolute()
        && !dir
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        && !dir.to_string_lossy().chars().any(char::is_control)
}

/// `vagrant ssh-config <machine>` for the right project: the runner has no cwd support, so the
/// project is selected via `VAGRANT_CWD`. Bounded (timeout + output cap) like every other
/// inventory command. `None` on any failure or on values that do not validate.
pub async fn vagrant_ssh_config(
    runner: &dyn CommandRunner,
    project_dir: &Path,
    machine: &str,
) -> Option<VagrantSsh> {
    let timeout = CommandLimits::default().timeout;
    vagrant_ssh_config_checked(runner, project_dir, machine, timeout)
        .await
        .ok()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SshConfigFailure {
    /// Vagrant reports the machine as not up (not created, powered off, ...).
    NotReady,
    TimedOut,
    Other,
}

/// Messages from Vagrant 2.4.9's `templates/locales/en.yml`; output may be hard-wrapped.
fn is_not_ready(stderr: &str) -> bool {
    let text = stderr.split_whitespace().collect::<Vec<_>>().join(" ");
    [
        "not yet ready for SSH",
        "has not yet been created",
        "VM not created",
        "VM is not currently running",
        "VM is powered off",
    ]
    .iter()
    .any(|m| text.contains(m))
}

/// `vagrant_ssh_config` with a caller-chosen time limit and the reason for a failure.
pub async fn vagrant_ssh_config_checked(
    runner: &dyn CommandRunner,
    project_dir: &Path,
    machine: &str,
    timeout: std::time::Duration,
) -> Result<VagrantSsh, SshConfigFailure> {
    if !validate::is_safe_path_segment(machine) || !is_plain_project_dir(project_dir) {
        return Err(SshConfigFailure::Other);
    }
    let env = [(
        "VAGRANT_CWD".to_string(),
        project_dir.to_string_lossy().into_owned(),
    )];
    let out = runner
        .run_bounded_with_env(
            "vagrant",
            &["ssh-config".to_string(), machine.to_string()],
            &env,
            CommandLimits {
                timeout,
                ..CommandLimits::default()
            },
        )
        .await
        .map_err(|e| {
            if e == "command timed out" {
                SshConfigFailure::TimedOut
            } else {
                SshConfigFailure::Other
            }
        })?;
    if !out.success {
        return Err(if is_not_ready(&out.stderr) {
            SshConfigFailure::NotReady
        } else {
            SshConfigFailure::Other
        });
    }
    parse_vagrant_ssh(&out.stdout).ok_or(SshConfigFailure::Other)
}

/// One `vagrant ssh-config` for every machine of the project, keyed by `Host` (the machine name).
/// Vagrant aborts at the first machine that is not ready, after printing the ones before it, so
/// the output is read whether or not the command succeeded. A name that is absent was not
/// reported; `None` means it was, with values that do not validate.
pub async fn vagrant_ssh_config_all(
    runner: &dyn CommandRunner,
    project_dir: &Path,
    timeout: std::time::Duration,
) -> HashMap<String, Option<VagrantSsh>> {
    if !is_plain_project_dir(project_dir) {
        return HashMap::new();
    }
    let env = [(
        "VAGRANT_CWD".to_string(),
        project_dir.to_string_lossy().into_owned(),
    )];
    let limits = CommandLimits {
        timeout,
        ..CommandLimits::default()
    };
    let Ok(out) = runner
        .run_bounded_with_env("vagrant", &["ssh-config".to_string()], &env, limits)
        .await
    else {
        return HashMap::new();
    };
    crate::services::local_runtime::parse_ssh_config_blocks(&out.stdout)
        .into_iter()
        .filter_map(|b| Some((b.host.clone()?, validated_ssh(b))))
        .collect()
}

fn parse_vagrant_ssh(stdout: &str) -> Option<VagrantSsh> {
    crate::services::local_runtime::parse_ssh_config_blocks(stdout)
        .into_iter()
        .next()
        .and_then(validated_ssh)
}

fn validated_ssh(block: crate::services::local_runtime::SshConfigBlock) -> Option<VagrantSsh> {
    let address = block
        .hostname
        .filter(|h| validate::is_safe_ip_address(h) || validate::is_safe_host_domain(h))?;
    let user = block.user.filter(|u| validate::is_safe_ssh_identifier(u))?;
    let identity_file = block
        .identity_file
        .filter(|i| Path::new(i).is_absolute() && validate::is_safe_ssh_identifier(i));
    Some(VagrantSsh {
        address,
        port: block.port.unwrap_or(22),
        user,
        identity_file,
    })
}

const SUPPORTED: [&str; 3] = ["virtualbox", "vmware_desktop", "vmware_fusion"];

/// Inventory row for one `global-status` entry before any on-disk detail is read. `None` for
/// providers we do not handle or ids/names that fail validation.
pub fn machine_from_entry(entry: &crate::services::local_runtime::VagrantEntry) -> Option<Machine> {
    if !SUPPORTED.contains(&entry.provider.as_str()) {
        return None;
    }
    // R5: Validate machine name, provider, and id before joining into filesystem paths
    if !validate::is_safe_path_segment(&entry.name)
        || !validate::is_safe_path_segment(&entry.provider)
        || !validate::is_safe_path_segment(&entry.id)
    {
        return None;
    }
    let runtime = if entry.provider == "virtualbox" {
        "virtualbox"
    } else {
        "vmware"
    };
    let mut m = Machine::new(runtime, &entry.id, &entry.name);
    m.id = format!("vagrant:{}", entry.id);
    m.orchestrator = Some("vagrant".into());
    m.environment = entry.directory.clone();
    m.state = entry.state.clone();
    Some(m)
}

pub(super) async fn discover(runner: &dyn CommandRunner) -> Result<Vec<Machine>, String> {
    let listing = run_command(runner, "vagrant", &["global-status"]).await?;
    let entries = crate::services::local_runtime::parse_vagrant_global_status(&listing);
    let mut result = vec![];
    for entry in &entries {
        let Some(mut m) = machine_from_entry(entry) else {
            continue;
        };

        // A project that no longer exists (or is not a plain absolute path) keeps its entry
        // with no runtime_id and no file access: reconcile then reports it "stale" instead of
        // the machine silently vanishing from the inventory.
        let project_dir = PathBuf::from(&entry.directory);
        let exists = is_plain_project_dir(&project_dir)
            && tokio::fs::metadata(&project_dir)
                .await
                .is_ok_and(|md| md.is_dir());
        if !exists {
            m.runtime_id = None;
            result.push(m);
            continue;
        }
        fill_from_project(runner, &mut m, entry, &project_dir).await;
        result.push(m);
    }
    Ok(result)
}

async fn fill_from_project(
    runner: &dyn CommandRunner,
    m: &mut Machine,
    entry: &crate::services::local_runtime::VagrantEntry,
    project_dir: &Path,
) {
    let runtime = m.runtime.clone();
    let machine_dir = project_dir
        .join(".vagrant/machines")
        .join(&entry.name)
        .join(&entry.provider);

    let raw_id = tokio::fs::read_to_string(machine_dir.join("id"))
        .await
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    // vagrant-vmware-desktop 3.x writes the ABSOLUTE .vmx path into `id` (older releases a
    // bare directory name), so for vmware accept that shape too, but only when it resolves to
    // a file inside this machine's own dir (rejects `..`, symlink escapes, other projects).
    if runtime == "vmware" {
        if let Some(id) = raw_id {
            let dir = machine_dir.clone();
            m.runtime_id = tokio::task::spawn_blocking(move || {
                if validate::is_safe_path_segment(&id) {
                    find_vmx(&dir.join(&id))
                } else {
                    contained_vmx(&dir, &id)
                }
            })
            .await
            .ok()
            .flatten();
        }
    } else {
        // Validate id content with path-segment validator before use
        m.runtime_id = raw_id.filter(|id| validate::is_safe_path_segment(id));
    }
    let id_file = machine_dir.join("id");
    m.created_at = tokio::task::spawn_blocking(move || details::created_ms(&id_file))
        .await
        .ok()
        .flatten();

    if let Some(vmx) = m.runtime_id.clone().filter(|_| runtime == "vmware") {
        if let Ok(text) = tokio::fs::read_to_string(&vmx).await {
            let parsed = parse_vmx(&text, &vmx);
            m.cpu = parsed.cpu;
            m.memory_gib = parsed.memory_gib;
            let mut m_clone = m.clone();
            let vmx_buf = PathBuf::from(&vmx);
            if let Ok(done) = tokio::task::spawn_blocking(move || {
                details::apply_vmx(&mut m_clone, &text, &vmx_buf);
                m_clone
            })
            .await
            {
                *m = done;
            }
        }
    }

    // D3 / Item 7: Fallback IP from local_runtime Vagrant static IP or ssh-config
    if m.ips.is_empty() {
        let pdir = project_dir.to_path_buf();
        let mname = entry.name.clone();
        let (static_ip, _) = tokio::task::spawn_blocking(move || {
            crate::services::local_runtime::find_static_vagrant_info(&pdir, &mname)
        })
        .await
        .unwrap_or((None, false));

        if let Some(ip) = static_ip {
            m.ips.push(ip);
        } else if entry.state.eq_ignore_ascii_case("running") {
            if let Some(ssh) = vagrant_ssh_config(runner, project_dir, &entry.name).await {
                // Port is not carried by `ips`; build_target re-reads ssh-config for it.
                if crate::services::inventory::identity::is_reachable_address(&ssh.address) {
                    m.ips.push(ssh.address);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::inventory::model::reconcile;
    use crate::services::process::CommandOutput;
    use async_trait::async_trait;
    use std::sync::Mutex;

    /// (args, env) of one bounded ssh-config call.
    type SshCall = (Vec<String>, Vec<(String, String)>);

    #[derive(Default)]
    struct FakeVagrantRunner {
        global_status: String,
        ssh_config: String,
        ssh_calls: Mutex<Vec<SshCall>>,
    }

    fn ok(stdout: &str) -> Result<CommandOutput, String> {
        Ok(CommandOutput {
            stdout: stdout.into(),
            stderr: String::new(),
            success: true,
        })
    }

    #[async_trait]
    impl CommandRunner for FakeVagrantRunner {
        // Anything inventory runs must be bounded; the unbounded entry point is a test failure.
        async fn run(&self, bin: &str, args: &[String]) -> Result<CommandOutput, String> {
            Err(format!("unbounded run: {bin} {args:?}"))
        }
        async fn run_bounded(
            &self,
            bin: &str,
            args: &[String],
            _limits: CommandLimits,
        ) -> Result<CommandOutput, String> {
            if bin == "vagrant" && args.first().map(String::as_str) == Some("global-status") {
                return ok(&self.global_status);
            }
            Err(format!("unexpected call: {bin} {args:?}"))
        }
        async fn run_bounded_with_env(
            &self,
            bin: &str,
            args: &[String],
            env: &[(String, String)],
            _limits: CommandLimits,
        ) -> Result<CommandOutput, String> {
            if bin == "vagrant" && args.first().map(String::as_str) == Some("ssh-config") {
                self.ssh_calls
                    .lock()
                    .unwrap()
                    .push((args.to_vec(), env.to_vec()));
                return ok(&self.ssh_config);
            }
            Err(format!("unexpected env call: {bin} {args:?}"))
        }
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "cd-vagrant-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn status_for(dir: &Path) -> String {
        format!(
            "id       name    provider   state   directory\n\
             ------------------------------------------------\n\
             1234567  node-1  virtualbox running {}\n",
            dir.display()
        )
    }

    #[tokio::test]
    async fn vagrant_fallback_ip_from_vagrantfile_when_provider_gives_none() {
        let dir = temp_dir("ip");
        std::fs::write(
            dir.join("Vagrantfile"),
            "Vagrant.configure(\"2\") do |config|\n  config.vm.define \"node-1\" do |node|\n    node.vm.network \"private_network\", ip: \"192.168.56.99\"\n  end\nend\n",
        )
        .unwrap();
        let runner = FakeVagrantRunner {
            global_status: status_for(&dir),
            ..Default::default()
        };

        let machines = discover(&runner).await.unwrap();
        assert_eq!(machines.len(), 1);
        assert_eq!(machines[0].ips, vec!["192.168.56.99"]);
        assert!(runner.ssh_calls.lock().unwrap().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn ssh_config_fallback_runs_in_project_via_vagrant_cwd_and_keeps_all_fields() {
        let dir = temp_dir("cwd");
        let runner = FakeVagrantRunner {
            ssh_config: "Host node-1\n  HostName 192.168.56.7\n  User ops\n  Port 2200\n  IdentityFile \"/keys/node-1\"\n".into(),
            ..Default::default()
        };

        let ssh = vagrant_ssh_config(&runner, &dir, "node-1").await.unwrap();
        assert_eq!(
            ssh,
            VagrantSsh {
                address: "192.168.56.7".into(),
                port: 2200,
                user: "ops".into(),
                identity_file: Some("/keys/node-1".into()),
            }
        );
        {
            let calls = runner.ssh_calls.lock().unwrap();
            assert_eq!(calls[0].0, vec!["ssh-config", "node-1"]);
            assert_eq!(
                calls[0].1,
                vec![(
                    "VAGRANT_CWD".to_string(),
                    dir.to_string_lossy().into_owned()
                )]
            );
        }

        // Hostile output / inputs never validate.
        let hostile = FakeVagrantRunner {
            ssh_config: "Host x\n  HostName -oProxyCommand=x\n  User ops\n".into(),
            ..Default::default()
        };
        assert!(vagrant_ssh_config(&hostile, &dir, "node-1").await.is_none());
        assert!(vagrant_ssh_config(&runner, &dir, "../x").await.is_none());
        assert!(vagrant_ssh_config(&runner, Path::new("rel/dir"), "node-1")
            .await
            .is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn ssh_config_all_runs_once_without_a_machine_and_validates_each_block() {
        let dir = temp_dir("all");
        let runner = FakeVagrantRunner {
            ssh_config: "Host a\n  HostName 192.168.56.7\n  User ops\n\nHost b\n  HostName -oProxyCommand=x\n  User ops\n".into(),
            ..Default::default()
        };

        let all = vagrant_ssh_config_all(&runner, &dir, CommandLimits::default().timeout).await;
        assert_eq!(all.len(), 2);
        assert_eq!(all["a"].as_ref().unwrap().address, "192.168.56.7");
        assert_eq!(all["b"], None);
        let calls = runner.ssh_calls.lock().unwrap();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].0, vec!["ssh-config"]);
        assert_eq!(calls[0].1[0].0, "VAGRANT_CWD");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Text copied from Vagrant 2.4.9 `templates/locales/en.yml`, hard-wrapped as there. A
    /// reworded release must be added to `is_not_ready`, not silently treated as `Other`.
    #[test]
    fn is_not_ready_matches_the_vagrant_2_4_messages() {
        for (key, message) in [
            (
                "en.vagrant.errors.ssh_not_ready",
                "The provider for this Vagrant-managed machine is reporting that it\nis not yet ready for SSH.",
            ),
            (
                "en.vagrant.commands.status.not_created",
                "The environment has not yet been created. Run `vagrant up` to",
            ),
            (
                "en.vagrant.commands.common.vm_not_created",
                "VM not created. Moving on...",
            ),
            (
                "en.vagrant.commands.common.vm_not_running",
                "VM is not currently running. Please, first bring it up with `vagrant up` then run this command.",
            ),
            (
                "en.vagrant.commands.status.poweroff",
                "The VM is powered off. To restart the VM, simply run `vagrant up`",
            ),
        ] {
            assert!(is_not_ready(message), "{key}");
        }
        assert!(!is_not_ready(
            "Vagrant failed to initialize at a very early stage"
        ));
    }

    #[tokio::test]
    async fn missing_project_dir_keeps_machine_and_reconcile_marks_it_stale() {
        let gone = std::env::temp_dir().join("clusterdeck_nonexistent_project_12345");
        let runner = FakeVagrantRunner {
            global_status: status_for(&gone),
            ..Default::default()
        };

        let machines = discover(&runner).await.unwrap();
        assert_eq!(machines.len(), 1);
        assert_eq!(machines[0].state, "running");
        let reconciled = reconcile(machines, &["virtualbox"]);
        assert_eq!(reconciled.len(), 1);
        assert_eq!(reconciled[0].state, "stale");
    }

    #[test]
    fn unsafe_ids_and_dirs_are_rejected() {
        for bad in ["../../etc", "/abs", "a/b", "safe\0evil"] {
            assert!(!validate::is_safe_path_segment(bad), "{bad}");
        }
        assert!(validate::is_safe_path_segment("abc-123_456"));
        assert!(!is_plain_project_dir(Path::new("relative/dir")));
        assert!(!is_plain_project_dir(Path::new("/var/log/../etc")));
        assert!(is_plain_project_dir(Path::new("/var/log")));
    }

    /// Project with a vmware_desktop machine whose `id` file holds `id_for(machine_dir)`.
    async fn vmware_discover(
        tag: &str,
        id_for: impl Fn(&Path) -> String,
    ) -> (PathBuf, Vec<Machine>) {
        let dir = temp_dir(tag);
        let machine_dir = dir.join(".vagrant/machines/master-1/vmware_desktop");
        std::fs::create_dir_all(machine_dir.join("uuid-1")).unwrap();
        std::fs::write(machine_dir.join("uuid-1/box.vmx"), "numvcpus = \"2\"\n").unwrap();
        std::fs::write(machine_dir.join("id"), id_for(&machine_dir)).unwrap();
        let runner = FakeVagrantRunner {
            global_status: format!(
                "id       name      provider        state   directory\n\
                 ------------------------------------------------\n\
                 1234567  master-1  vmware_desktop  running {}\n",
                dir.display()
            ),
            ..Default::default()
        };
        (dir, discover(&runner).await.unwrap())
    }

    #[tokio::test]
    async fn vmware_absolute_vmx_id_inside_machine_dir_is_not_stale() {
        let (dir, machines) = vmware_discover("absvmx", |md| {
            format!("{}\n", md.join("uuid-1/box.vmx").display())
        })
        .await;
        let expected = std::fs::canonicalize(
            dir.join(".vagrant/machines/master-1/vmware_desktop/uuid-1/box.vmx"),
        )
        .unwrap()
        .to_string_lossy()
        .into_owned();
        assert_eq!(machines[0].runtime_id.as_deref(), Some(expected.as_str()));
        // No live VMware observation to match: with a runtime_id it stays "running", not "stale".
        let reconciled = reconcile(machines, &[]);
        assert_eq!(reconciled[0].state, "running");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn vmware_absolute_vmx_id_outside_machine_dir_is_rejected() {
        let other = temp_dir("outside");
        std::fs::write(other.join("evil.vmx"), "").unwrap();
        let target = other.join("evil.vmx");
        let (dir, machines) =
            vmware_discover("absout", |_| format!("{}\n", target.display())).await;
        assert_eq!(machines[0].runtime_id, None);
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&other);
    }

    #[tokio::test]
    async fn vmware_legacy_uuid_dir_id_still_resolves() {
        let (dir, machines) = vmware_discover("legacy", |_| "uuid-1\n".into()).await;
        assert!(machines[0]
            .runtime_id
            .as_deref()
            .is_some_and(|p| p.ends_with("uuid-1/box.vmx")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn vmware_absolute_vmx_id_symlink_escaping_machine_dir_is_rejected() {
        let other = temp_dir("symtarget");
        let target = other.join("outside.vmx");
        std::fs::write(&target, "").unwrap();
        let (dir, machines) = vmware_discover("symlink", |md| {
            let link = md.join("uuid-1/link.vmx");
            std::os::unix::fs::symlink(&target, &link).unwrap();
            format!("{}\n", link.display())
        })
        .await;
        assert_eq!(machines[0].runtime_id, None);
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&other);
    }
}
