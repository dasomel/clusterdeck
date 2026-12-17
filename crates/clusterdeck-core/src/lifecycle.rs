//! App start/stop hooks shared by every shell (Tauri or SwiftUI).
//!
//! ADR-0009: SSH API tunnels are children of the app process, so a crash can leave `ssh -N`
//! behind (reaped on the next start) and a clean exit must stop them.

use crate::commands;
use crate::services::{paths::ClusterDeckPaths, process::SystemRunner, tunnel};

/// Reaps orphaned tunnels from a previous run, restores the tunnels the last session had, then
/// runs the local-DNS startup check. Never blocks the UI: call it from a spawned task.
pub async fn startup() {
    if let Ok(paths) = ClusterDeckPaths::resolve() {
        let runner = SystemRunner;
        for r in tunnel::reap_orphans(&runner, &paths, tunnel::global()).await {
            if let tunnel::ReapOutcome::Killed { pid } = r.outcome {
                eprintln!(
                    "[ClusterDeck] reaped orphaned SSH tunnel (PID {}, profile '{}')",
                    pid, r.profile_id
                );
            }
        }
        // Issue #111: after reaping (so preferred ports are free), bring back the tunnels of
        // profiles that had one when the app last exited.
        for (profile_id, outcome) in
            commands::connection::restore_tunnels(tunnel::global(), &runner, &paths).await
        {
            if let Err(e) = outcome {
                eprintln!("[ClusterDeck] could not restore API tunnel for '{profile_id}': {e}");
            }
        }
    }
    // D4: never blocks startup; prompts only if our resolver files must be removed.
    commands::local_dns::startup_task().await;
}

/// Stops every tunnel this process started.
pub async fn shutdown() {
    tunnel::global().stop_all(&SystemRunner).await;
}
