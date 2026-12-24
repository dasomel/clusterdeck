//! ADR-0011 D-RECOVER: unprivileged agent recovery comes before D-DEAD.

use super::*;
use crate::services::local_dns::zone_file::write_zones;
use std::time::Duration;

const GRACE: Duration = Duration::from_secs(2);

/// One `LocalDns` profile with its resolver file installed, as a previous session left it.
fn installed(f: &Fake) -> (ClusterDeckPaths, PathBuf) {
    let paths = f.cd_paths();
    store::upsert_profile(&paths, profile("cka", HostMapping::LocalDns, &[])).unwrap();
    let file = f.resolver.join("cka.clusterdeck.internal");
    std::fs::write(
        &file,
        render_resolver_file("cka", DEFAULT_DNS_PORT).unwrap(),
    )
    .unwrap();
    // The previous session also left the records the responder reloads.
    write_zones(
        &f.agent_paths.zones,
        &ZonesFile {
            version: ZONES_FILE_VERSION,
            generation: 1,
            port: DEFAULT_DNS_PORT,
            zones: Vec::new(),
        },
    )
    .unwrap();
    (paths, file)
}

fn short_grace(f: &Fake) -> ManagerEnv<'_> {
    let mut env = f.env();
    env.startup_grace = GRACE;
    env.startup_poll = Duration::from_millis(100);
    env
}

#[tokio::test(start_paused = true)]
async fn startup_reloads_an_unloaded_agent_and_keeps_resolvers_without_privilege() {
    let f = Fake::new();
    let (paths, file) = installed(&f);

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    assert!(file.exists());
    assert_eq!(f.count("launchctl bootstrap"), 1);
    assert_eq!(f.count("osascript"), 0);
}

#[tokio::test(start_paused = true)]
async fn startup_retries_a_failed_reload_once_before_giving_up() {
    let f = Fake::new();
    let (paths, file) = installed(&f);
    *f.bootstrap_failures.lock().unwrap() = 1;

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    assert!(file.exists());
    assert_eq!(f.count("launchctl bootstrap"), 2);
    assert_eq!(f.count("osascript"), 0);
}

#[tokio::test(start_paused = true)]
async fn startup_sweeps_after_the_reload_and_its_retry_both_fail() {
    let f = Fake::new();
    let (paths, file) = installed(&f);
    *f.bootstrap_failures.lock().unwrap() = usize::MAX;
    let start = tokio::time::Instant::now();

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    assert!(!file.exists(), "nothing may point at a dead responder");
    assert_eq!(f.count("launchctl bootstrap"), 2);
    assert_eq!(f.count("osascript"), 1);
    assert!(start.elapsed() >= GRACE * 2);
}

#[tokio::test(start_paused = true)]
async fn startup_sweeps_immediately_when_the_port_is_squatted() {
    let f = Fake::new();
    let (paths, file) = installed(&f);
    *f.squatter.lock().unwrap() = true;
    // Far beyond what lock contention between tests can add to the paused clock.
    let mut env = f.env();
    env.startup_grace = Duration::from_secs(24 * 60 * 60);
    let start = tokio::time::Instant::now();

    startup_with(&paths, &env).await.unwrap();

    assert!(!file.exists());
    assert_eq!(f.count("launchctl bootstrap"), 0);
    assert_eq!(f.count("osascript"), 1);
    assert!(start.elapsed() < env.startup_grace);
}

#[tokio::test(start_paused = true)]
async fn startup_installs_an_updated_binary_before_waiting_for_ownership() {
    let f = Fake::new();
    let (paths, file) = installed(&f);
    f.set_loaded(true);
    agent::atomic_write(&f.agent_paths.binary, b"binary-v0", 0o755).unwrap();

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    let calls = f.calls();
    assert!(
        calls.contains(&"launchctl bootstrap binary-v1".to_string()),
        "{calls:?}"
    );
    assert_eq!(f.count("launchctl bootstrap"), 1);
    assert!(file.exists());
    assert_eq!(f.count("osascript"), 0);
}

#[tokio::test(start_paused = true)]
async fn startup_reloads_onto_an_updated_binary_after_a_squatter_sweep() {
    let f = Fake::new();
    let (paths, _file) = installed(&f);
    f.set_loaded(true);
    *f.squatter.lock().unwrap() = true;
    agent::atomic_write(&f.agent_paths.binary, b"binary-v0", 0o755).unwrap();

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    let calls = f.calls();
    assert!(
        calls.contains(&"launchctl bootstrap binary-v1".to_string()),
        "{calls:?}"
    );
    assert_eq!(f.count("launchctl bootstrap"), 1);
}

#[tokio::test(start_paused = true)]
async fn startup_without_local_dns_profiles_does_nothing() {
    let f = Fake::new();
    let paths = f.cd_paths();
    store::upsert_profile(&paths, profile("ckh", HostMapping::Hosts, &[])).unwrap();

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    assert_eq!(f.total_calls(), 0);
    assert!(!f.agent_paths.binary.exists() && !f.agent_paths.plist.exists());
}

#[tokio::test(start_paused = true)]
async fn startup_does_not_start_an_agent_when_no_resolver_file_is_installed() {
    let f = Fake::new();
    let paths = f.cd_paths();
    store::upsert_profile(&paths, profile("cka", HostMapping::LocalDns, &[])).unwrap();

    startup_with(&paths, &short_grace(&f)).await.unwrap();

    assert_eq!(f.count("launchctl bootstrap"), 0);
    assert_eq!(f.count("osascript"), 0);
}

#[tokio::test(start_paused = true)]
async fn records_only_apply_recovers_a_dead_agent() {
    let f = Fake::new();
    let (_paths, file) = installed(&f);

    manager::apply_records_only(&f.env(), &[]).await.unwrap();

    assert!(file.exists());
    assert_eq!(f.count("launchctl bootstrap"), 1);
    assert_eq!(f.count("osascript"), 0);
}

#[tokio::test(start_paused = true)]
async fn records_only_apply_reports_a_failed_recovery_and_leaves_resolvers() {
    for squatted in [false, true] {
        let f = Fake::new();
        let (_paths, file) = installed(&f);
        *f.squatter.lock().unwrap() = squatted;
        *f.bootstrap_failures.lock().unwrap() = usize::MAX;

        let err = manager::apply_records_only(&f.env(), &[])
            .await
            .unwrap_err();

        assert!(err.contains("press Sync"), "{err}");
        assert!(file.exists());
        assert_eq!(f.count("launchctl bootstrap"), usize::from(!squatted));
        assert_eq!(f.count("osascript"), 0);
    }
}
