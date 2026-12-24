//! "This VM was recreated" facts (ADR-0017, amendment 2026-12-24): what Connect healed on its own.
//! Messages carry host names, addresses and ports only -- never key material, fingerprints or
//! kubeconfig contents.

use std::collections::hash_map::DefaultHasher;
use std::collections::BTreeSet;
use std::future::Future;
use std::hash::{Hash, Hasher};
use std::path::Path;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::services::config::{Host, Profile};
use crate::services::inventory::identity::is_loopback_address;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecreateNotice {
    /// RFC3339; also the identity the shell stores a dismissal under.
    pub detected_at: String,
    pub healed: Vec<String>,
}

tokio::task_local! {
    static RETRUSTED: Mutex<BTreeSet<String>>;
}

/// Runs `future` and returns the hosts whose changed SSH host key it pruned and re-learned.
pub(crate) async fn track_host_keys<F: Future>(future: F) -> (F::Output, Vec<String>) {
    RETRUSTED
        .scope(Mutex::default(), async {
            let output = future.await;
            let labels = RETRUSTED
                .with(|set| std::mem::take(&mut *set.lock().unwrap_or_else(|e| e.into_inner())));
            (output, labels.into_iter().collect())
        })
        .await
}

/// No-op outside `track_host_keys`.
pub(crate) fn host_key_retrusted(label: &str) {
    let _ = RETRUSTED.try_with(|set| {
        set.lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(label.to_string());
    });
}

pub(crate) fn host_key_message(label: &str) -> String {
    format!("SSH host key for {label} changed — re-trusted")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct EndpointMove {
    pub message: String,
    /// False for a loopback forward that only changed port (a plain Lima/Colima restart).
    pub healed: bool,
}

/// Hosts whose address or port differ, matched by name (or the only host on both sides).
pub(crate) fn endpoint_moves(before: &Profile, after: &Profile) -> Vec<EndpointMove> {
    let single = before.hosts.len() == 1 && after.hosts.len() == 1;
    after
        .hosts
        .iter()
        .filter_map(|new: &Host| {
            let old = before
                .hosts
                .iter()
                .find(|h| h.name == new.name)
                .or_else(|| before.hosts.first().filter(|_| single))?;
            if old.address == new.address && old.port == new.port {
                return None;
            }
            let (from, to) = if old.port == new.port {
                (old.address.clone(), new.address.clone())
            } else {
                (
                    format!("{}:{}", old.address, old.port),
                    format!("{}:{}", new.address, new.port),
                )
            };
            Some(EndpointMove {
                message: format!("Endpoint {} moved {from}→{to}", new.name),
                healed: old.address != new.address || !is_loopback_address(&new.address),
            })
        })
        .collect()
}

/// Hashes of a stored kubeconfig's API server and cluster CA; the values are not retained.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ClusterIdentity {
    server: u64,
    ca: u64,
    /// A loopback server is a port forward whose port can change on a plain VM restart.
    loopback: bool,
}

/// Reads the current context's cluster (the first cluster if no current context is set). A
/// file-path `certificate-authority` is out of scope: only inline `certificate-authority-data`
/// is compared, so a CA replaced behind a path is not detected.
pub(crate) fn cluster_identity(kubeconfig_path: &Path) -> Option<ClusterIdentity> {
    let raw = std::fs::read_to_string(kubeconfig_path).ok()?;
    let value: serde_yaml::Value = serde_yaml::from_str(&raw).ok()?;
    let named = |list: &str, name: &str| {
        value
            .get(list)?
            .as_sequence()?
            .iter()
            .find(|entry| entry.get("name").and_then(|v| v.as_str()) == Some(name))
    };
    let current = value
        .get("current-context")
        .and_then(|v| v.as_str())
        .filter(|name| !name.is_empty());
    let entry = match current {
        Some(context) => {
            let cluster = named("contexts", context)?
                .get("context")?
                .get("cluster")?
                .as_str()?;
            named("clusters", cluster)?
        }
        None => value.get("clusters")?.get(0)?,
    };
    let cluster = entry.get("cluster")?;
    let hash = |key: &str| {
        let mut hasher = DefaultHasher::new();
        cluster.get(key).and_then(|v| v.as_str()).hash(&mut hasher);
        hasher.finish()
    };
    let authority = cluster
        .get("server")
        .and_then(|v| v.as_str())
        .map(|s| s.split_once("://").map_or(s, |(_, rest)| rest))
        .map(|rest| rest.split('/').next().unwrap_or(rest))
        .unwrap_or("");
    let loopback = ["127.0.0.1", "localhost", "[::1]"]
        .iter()
        .any(|h| authority == *h || authority.starts_with(&format!("{h}:")));
    Some(ClusterIdentity {
        server: hash("server"),
        ca: hash("certificate-authority-data"),
        loopback,
    })
}

/// `app_chosen_server`: a bastion profile's server is the local tunnel port (or its fallback),
/// which says nothing about the cluster, so only the CA counts there. The same holds for a
/// loopback port forward on both sides (a Lima/Colima restart may move its port).
pub(crate) fn kubeconfig_change(
    before: ClusterIdentity,
    after: ClusterIdentity,
    app_chosen_server: bool,
) -> Option<&'static str> {
    if before.ca != after.ca {
        Some("Kubeconfig refreshed (new cluster CA)")
    } else if before.server != after.server
        && !app_chosen_server
        && !(before.loopback && after.loopback)
    {
        Some("Kubeconfig refreshed (new API server)")
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn profile(hosts: &[(&str, &str, u16)]) -> Profile {
        let mut yaml = String::from("id: p\nname: p\nbastion: null\nkubeconfig: null\nbootstrap:\n  enabled: false\n  retries: 1\n  retry_delay_secs: 1\nhosts:\n");
        for (name, address, port) in hosts {
            yaml.push_str(&format!(
                "- name: {name}\n  address: {address}\n  port: {port}\n  user: u\n  identity_file: null\n"
            ));
        }
        serde_yaml::from_str(&yaml).unwrap()
    }

    #[test]
    fn endpoint_moves_reports_address_and_port_changes_only() {
        let before = profile(&[("cp1", "10.0.0.5", 22), ("w1", "10.0.0.6", 22)]);
        assert!(endpoint_moves(&before, &before).is_empty());
        let after = profile(&[("cp1", "10.0.0.7", 22), ("w1", "10.0.0.6", 2222)]);
        let moves = endpoint_moves(&before, &after);
        assert_eq!(
            messages(&moves),
            [
                "Endpoint cp1 moved 10.0.0.5→10.0.0.7",
                "Endpoint w1 moved 10.0.0.6:22→10.0.0.6:2222"
            ]
        );
        assert!(moves.iter().all(|m| m.healed));
    }

    fn messages(moves: &[EndpointMove]) -> Vec<&str> {
        moves.iter().map(|m| m.message.as_str()).collect()
    }

    #[test]
    fn loopback_port_only_move_is_not_a_heal() {
        for address in ["127.0.0.1", "'::1'", "localhost"] {
            let moves = endpoint_moves(
                &profile(&[("vm", address, 50000)]),
                &profile(&[("vm", address, 50001)]),
            );
            assert_eq!(moves.len(), 1, "{address}");
            assert!(!moves[0].healed, "{address}");
        }
    }

    #[test]
    fn loopback_address_change_is_a_heal() {
        let moves = endpoint_moves(
            &profile(&[("vm", "127.0.0.1", 50000)]),
            &profile(&[("vm", "192.168.64.3", 22)]),
        );
        assert!(moves[0].healed);
    }

    #[test]
    fn endpoint_moves_follows_a_renamed_single_host() {
        let moved = endpoint_moves(
            &profile(&[("old", "10.0.0.5", 22)]),
            &profile(&[("new", "10.0.0.7", 22)]),
        );
        assert_eq!(messages(&moved), ["Endpoint new moved 10.0.0.5→10.0.0.7"]);
    }

    #[test]
    fn kubeconfig_change_compares_ca_and_server() {
        let dir = std::env::temp_dir().join(format!("cd-recreate-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let read = |name: &str, server: &str, ca: &str| {
            let path = dir.join(name);
            std::fs::write(
                &path,
                format!("clusters:\n- cluster:\n    server: {server}\n    certificate-authority-data: {ca}\n"),
            )
            .unwrap();
            cluster_identity(&path).unwrap()
        };
        let base = read("a", "https://10.0.0.5:6443", "AAAA");
        let new_ca = read("b", "https://10.0.0.5:6443", "BBBB");
        let moved = read("c", "https://10.0.0.7:6443", "AAAA");
        assert_eq!(kubeconfig_change(base, base, false), None);
        assert_eq!(
            kubeconfig_change(base, new_ca, true),
            Some("Kubeconfig refreshed (new cluster CA)")
        );
        assert_eq!(
            kubeconfig_change(base, moved, false),
            Some("Kubeconfig refreshed (new API server)")
        );
        assert_eq!(kubeconfig_change(base, moved, true), None);
        let lo = read("d", "https://127.0.0.1:6443", "AAAA");
        let lo_moved = read("e", "https://127.0.0.1:50123", "AAAA");
        assert_eq!(kubeconfig_change(lo, lo_moved, false), None);
        assert!(cluster_identity(&dir.join("absent")).is_none());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn cluster_identity_reads_the_current_contexts_cluster() {
        let dir = std::env::temp_dir().join(format!("cd-recreate-ctx-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let read = |name: &str, first_ca: &str, current_ca: &str| {
            let path = dir.join(name);
            std::fs::write(
                &path,
                format!(
                    "current-context: b\nclusters:\n- name: a\n  cluster:\n    certificate-authority-data: {first_ca}\n- name: cb\n  cluster:\n    certificate-authority-data: {current_ca}\ncontexts:\n- name: b\n  context:\n    cluster: cb\n"
                ),
            )
            .unwrap();
            cluster_identity(&path).unwrap()
        };
        let base = read("a", "AAAA", "BBBB");
        assert_eq!(base, read("b", "CCCC", "BBBB"));
        assert_ne!(base, read("c", "AAAA", "CCCC"));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[tokio::test]
    async fn host_keys_are_collected_once_and_only_inside_the_scope() {
        host_key_retrusted("outside");
        let ((), labels) = track_host_keys(async {
            host_key_retrusted("cp1");
            host_key_retrusted("cp1");
        })
        .await;
        assert_eq!(labels, ["cp1"]);
    }
}
