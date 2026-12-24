use std::path::PathBuf;

use crate::commands::local_dns::SystemDns;
use crate::services::doctor::{self, DoctorDeps, DoctorReport};
use crate::services::paths::ClusterDeckPaths;
use crate::services::process::SystemRunner;
use crate::services::{hosts_file, store, tunnel};

/// Read-only diagnosis of every hop (ADR-0017 D2). The stored profile is used as-is: the
/// refreshing loaders persist endpoints, so they are deliberately not used here.
pub async fn diagnose_profile(profile_id: String) -> Result<DoctorReport, String> {
    let paths = ClusterDeckPaths::resolve()?;
    let profile = store::get_profile(&paths, &profile_id)?;
    let home = std::env::var("HOME").map_err(|e| e.to_string())?;
    let ssh_config_path = PathBuf::from(home).join(".ssh").join("config");
    let dns = SystemDns::resolve();
    let dns_env = dns.as_ref().ok().map(SystemDns::env);
    let deps = DoctorDeps {
        runner: &SystemRunner,
        paths: &paths,
        tunnels: tunnel::global(),
        ssh_config_path: &ssh_config_path,
        hosts_path: std::path::Path::new(hosts_file::HOSTS_FILE_PATH),
        dns: dns_env.as_ref(),
    };
    Ok(doctor::diagnose(&deps, &profile).await)
}
