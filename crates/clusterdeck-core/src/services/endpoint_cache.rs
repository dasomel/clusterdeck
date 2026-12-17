//! Last-known discovered-endpoints cache (`<dns_dir>/endpoints.json`), keyed by profile id.
//! Lives in the core so local-DNS orchestration and service-login planning read the same
//! file under the same lock.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Mutex as StdMutex;

use crate::services::k8s_endpoints::DiscoveredEndpoint;
use crate::services::local_dns::agent;
use crate::services::validate::{is_safe_host_domain, is_safe_ip_address};

/// Serializes the cache's read-modify-write cycles (separate from the manager's mutex, which
/// only covers apply/teardown/sweep).
pub(crate) static CACHE_LOCK: StdMutex<()> = StdMutex::new(());

pub(crate) type EndpointCache = HashMap<String, Vec<DiscoveredEndpoint>>;

/// A missing or unreadable cache is an empty one: records reappear on the next sync.
pub(crate) fn cache_load(path: &Path) -> EndpointCache {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

pub(crate) fn cache_update(path: &Path, f: impl FnOnce(&mut EndpointCache)) -> Result<(), String> {
    let _guard = CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut cache = cache_load(path);
    f(&mut cache);
    let json = serde_json::to_vec(&cache).map_err(|e| e.to_string())?;
    agent::atomic_write(path, &json, 0o600)
}

/// Last-known endpoints of one profile (empty when there is no cache entry).
pub fn cached_endpoints(cache_file: &Path, profile_id: &str) -> Vec<DiscoveredEndpoint> {
    cache_load(cache_file)
        .remove(profile_id)
        .unwrap_or_default()
}

/// Drops a deleted profile's entry (any mapping: Hosts mode writes the cache too), so a later
/// profile with the same id never inherits its kind attribution.
pub fn remove_cached_endpoints(cache_file: &Path, profile_id: &str) -> Result<(), String> {
    cache_update(cache_file, |c| {
        c.remove(profile_id);
    })
}

/// Kinds in `succeeded` are replaced by exactly their fresh results; everything else already
/// known is kept. `None` means "the whole list is fresh".
pub fn merge_endpoints(
    existing: Vec<DiscoveredEndpoint>,
    discovered: &[DiscoveredEndpoint],
    succeeded_kinds: Option<&[String]>,
) -> Vec<DiscoveredEndpoint> {
    match succeeded_kinds {
        Some(succeeded) => {
            let mut merged: Vec<DiscoveredEndpoint> = existing
                .into_iter()
                .filter(|ep| !succeeded.iter().any(|k| k == &ep.source))
                .collect();
            for ep in discovered {
                if succeeded.iter().any(|k| k == &ep.source)
                    && is_safe_host_domain(&ep.host)
                    && is_safe_ip_address(&ep.ip)
                {
                    merged.push(ep.clone());
                }
            }
            let mut dedup_map = std::collections::BTreeMap::new();
            for ep in merged {
                if !dedup_map.contains_key(&ep.host) {
                    dedup_map.insert(ep.host.clone(), ep);
                }
            }
            dedup_map.into_values().collect()
        }
        None => discovered
            .iter()
            .filter(|ep| is_safe_host_domain(&ep.host) && is_safe_ip_address(&ep.ip))
            .cloned()
            .collect(),
    }
}

pub fn update_endpoint_cache(
    cache_file: &Path,
    profile_id: &str,
    discovered: &[DiscoveredEndpoint],
    succeeded_kinds: Option<&[String]>,
) -> Result<Vec<DiscoveredEndpoint>, String> {
    let _guard = CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut cache = cache_load(cache_file);
    let existing = cache.remove(profile_id).unwrap_or_default();
    let updated = merge_endpoints(existing, discovered, succeeded_kinds);

    cache.insert(profile_id.to_string(), updated.clone());
    let json = serde_json::to_vec(&cache).map_err(|e| e.to_string())?;
    agent::atomic_write(cache_file, &json, 0o600)?;
    Ok(updated)
}
