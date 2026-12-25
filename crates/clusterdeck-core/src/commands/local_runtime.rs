use std::path::Path;
use std::str::FromStr;

use crate::services::local_runtime::{self, DiscoveredLocalHost};
use crate::services::local_runtime_delete_plan::{self, DeletePlan};
use crate::services::local_runtime_group_delete::{self, GroupDeleteResult};
use crate::services::local_runtime_lifecycle::{
    self, DeletableRuntimeProvider, LifecycleActionResult, LifecycleGuard, LocalRuntimeProvider,
};
use crate::services::paths::ClusterDeckPaths;
use crate::services::process::{CommandRunner, SystemRunner};
use crate::services::store;

pub async fn detect_local_hosts() -> Result<Vec<DiscoveredLocalHost>, String> {
    let runner = SystemRunner;
    local_runtime::detect_local_hosts(&runner).await
}

/// Saved terminal after the sink-side catalog + installed check; the note says the default was
/// used because the saved one is gone.
async fn configured_terminal(
    runner: &SystemRunner,
) -> Result<(Option<String>, Option<String>), String> {
    use crate::services::app_settings::{self, AppKind};
    let paths = ClusterDeckPaths::resolve()?;
    let saved = app_settings::load_settings(&paths).terminal;
    app_settings::resolve_choice(runner, AppKind::Terminal, saved.as_deref(), "Terminal").await
}

fn parse_provider(provider: &str) -> Result<LocalRuntimeProvider, String> {
    LocalRuntimeProvider::from_str(provider)
}

/// Start/Stop/Restart are the only actions guarded against a second concurrent invocation on the
/// same instance (ADR-0007 D5) — they mutate long-running VM state, unlike Shell/Copy which are
/// instant and non-mutating.
pub async fn start_local_runtime(
    guard: &LifecycleGuard,
    provider: String,
    instance_name: String,
) -> Result<LifecycleActionResult, String> {
    let runner = SystemRunner;
    // For Vagrant, `instance_name` is the profile's project directory (ADR-0012).
    if provider == "vagrant" {
        let key = LocalRuntimeProvider::Vagrant.key(&instance_name);
        let _lock = guard.try_acquire(key)?;
        let paths = ClusterDeckPaths::resolve()?;
        return start_stored_vagrant_project(&runner, &paths, &instance_name).await;
    }
    let provider = parse_provider(&provider)?;
    let _lock = guard.try_acquire(provider.key(&instance_name))?;
    local_runtime_lifecycle::start_instance(&runner, provider, &instance_name).await
}

/// `vagrant up` evaluates the Vagrantfile, so the directory must be the Vagrant binding of a
/// stored profile (as stored, or its canonical path), not merely a caller-supplied project.
async fn start_stored_vagrant_project(
    runner: &dyn CommandRunner,
    paths: &ClusterDeckPaths,
    project_dir: &str,
) -> Result<LifecycleActionResult, String> {
    let requested = Path::new(project_dir);
    let stored = store::load_profiles(paths)?.into_iter().any(|p| {
        p.local_runtime.is_some_and(|source| {
            source.provider == LocalRuntimeProvider::Vagrant
                && (source.instance == project_dir
                    || std::fs::canonicalize(&source.instance).is_ok_and(|dir| dir == requested))
        })
    });
    if !stored {
        return Err(format!(
            "no profile is bound to this Vagrant project: {project_dir}"
        ));
    }
    local_runtime_lifecycle::start_vagrant_project(runner, project_dir).await
}

pub async fn stop_local_runtime(
    guard: &LifecycleGuard,
    provider: String,
    instance_name: String,
) -> Result<LifecycleActionResult, String> {
    let provider = parse_provider(&provider)?;
    let _lock = guard.try_acquire(provider.key(&instance_name))?;
    let runner = SystemRunner;
    local_runtime_lifecycle::stop_instance(&runner, provider, &instance_name).await
}

pub async fn restart_local_runtime(
    guard: &LifecycleGuard,
    provider: String,
    instance_name: String,
) -> Result<LifecycleActionResult, String> {
    let provider = parse_provider(&provider)?;
    let _lock = guard.try_acquire(provider.key(&instance_name))?;
    let runner = SystemRunner;
    local_runtime_lifecycle::restart_instance(&runner, provider, &instance_name).await
}

pub async fn open_local_runtime_shell(
    provider: String,
    instance_name: String,
) -> Result<Option<String>, String> {
    let provider = parse_provider(&provider)?;
    let runner = SystemRunner;
    let (terminal, note) = configured_terminal(&runner).await?;
    local_runtime_lifecycle::open_shell(&runner, provider, &instance_name, terminal.as_deref())
        .await?;
    Ok(note)
}

pub async fn open_local_runtime_context(
    provider: String,
    instance_name: String,
) -> Result<Option<String>, String> {
    let provider = parse_provider(&provider)?;
    let runner = SystemRunner;
    let (terminal, note) = configured_terminal(&runner).await?;
    local_runtime_lifecycle::open_context_shell(
        &runner,
        provider,
        &instance_name,
        terminal.as_deref(),
    )
    .await?;
    Ok(note)
}

/// Read-only: the exact target(s) a delete of one machine would remove right now (ADR-0012 D11).
/// For Vagrant, `project_dir` is the machine's project directory as listed by the inventory.
pub async fn plan_local_runtime_delete(
    provider: String,
    instance_name: String,
    project_dir: Option<String>,
) -> Result<DeletePlan, String> {
    let provider = DeletableRuntimeProvider::from_str(&provider)?;
    let runner = SystemRunner;
    local_runtime_delete_plan::plan_instance(
        &runner,
        provider,
        &instance_name,
        project_dir.as_deref(),
    )
    .await
}

/// Read-only: the exact members (and stale cache entries a prune would drop) of one environment.
pub async fn plan_environment_delete(environment: String) -> Result<DeletePlan, String> {
    let runner = SystemRunner;
    local_runtime_group_delete::plan_environment(&runner, &environment).await
}

/// Permanently deletes one machine, only if a fresh plan equals the `plan` the user confirmed
/// (ADR-0012 D11). Shares `LifecycleGuard` with start/stop/restart so a delete and a lifecycle
/// action on the same instance exclude each other. `plan` is compared, never used as argv.
pub async fn delete_local_runtime(
    guard: &LifecycleGuard,
    plan: DeletePlan,
) -> Result<LifecycleActionResult, String> {
    let runner = SystemRunner;
    local_runtime_delete_plan::delete_instance(&runner, guard, plan).await
}

/// Deletes every machine of one Infrastructure environment group (ADR-0012 D7), only if a fresh
/// plan equals the confirmed `plan`. `environment` is only ever compared against a fresh
/// inventory, never placed in argv.
pub async fn delete_environment_group(
    guard: &LifecycleGuard,
    environment: String,
    plan: DeletePlan,
) -> Result<GroupDeleteResult, String> {
    let runner = SystemRunner;
    local_runtime_group_delete::delete_environment(&runner, guard, &environment, plan).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::config::{LocalRuntimeSource, Profile};
    use crate::services::process::CommandOutput;
    use async_trait::async_trait;
    use std::sync::Mutex;

    #[derive(Default)]
    struct Recorder {
        calls: Mutex<Vec<String>>,
    }

    #[async_trait]
    impl CommandRunner for Recorder {
        async fn run(&self, bin: &str, _args: &[String]) -> Result<CommandOutput, String> {
            self.calls.lock().unwrap().push(bin.to_string());
            Ok(CommandOutput {
                stdout: "up".to_string(),
                stderr: String::new(),
                success: true,
            })
        }
    }

    fn vagrant_dir(root: &Path, name: &str) -> String {
        let dir = root.join(name);
        std::fs::create_dir_all(dir.join(".vagrant/machines")).unwrap();
        std::fs::write(dir.join("Vagrantfile"), "").unwrap();
        std::fs::canonicalize(dir).unwrap().display().to_string()
    }

    #[tokio::test]
    async fn vagrant_start_requires_a_stored_profile_bound_to_the_directory() {
        let root = std::env::temp_dir().join(format!("cd-vagrant-bound-{}", std::process::id()));
        std::fs::remove_dir_all(&root).ok();
        let bound = vagrant_dir(&root, "bound");
        let other = vagrant_dir(&root, "other");
        let paths = ClusterDeckPaths::at(root.join("base"));
        paths.ensure_dirs().unwrap();
        let mut profile: Profile = serde_yaml::from_str(
            "id: lab\nname: Lab\nhosts:\n- name: h\n  address: 192.0.2.5\n  user: u\n  \
             identity_file: null\nbootstrap:\n  enabled: false\n  retries: 1\n  \
             retry_delay_secs: 1\nkubeconfig: null\n",
        )
        .unwrap();
        profile.local_runtime = Some(LocalRuntimeSource {
            provider: LocalRuntimeProvider::Vagrant,
            instance: bound.clone(),
        });
        store::upsert_profile(&paths, profile).unwrap();
        let runner = Recorder::default();

        let err = start_stored_vagrant_project(&runner, &paths, &other)
            .await
            .unwrap_err();
        assert!(err.contains("no profile is bound"), "{err}");
        assert!(runner.calls.lock().unwrap().is_empty());

        assert!(start_stored_vagrant_project(&runner, &paths, &bound)
            .await
            .is_ok());
        assert_eq!(*runner.calls.lock().unwrap(), ["vagrant"]);
        std::fs::remove_dir_all(&root).ok();
    }
}
