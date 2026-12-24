#![allow(dead_code)]

use std::path::{Path, PathBuf};

use crate::services::config::{
    BootstrapPolicy, Host, KubeconfigSource, LocalRuntimeSource, Profile,
};

#[derive(Debug, Clone)]
pub struct Target {
    pub vagrant_project_dir: Option<PathBuf>,
    pub id: String,
    pub name: String,
    pub hosts: Vec<Host>,
    pub local_runtime: Option<LocalRuntimeSource>,
    pub kubeconfig_path: String,
    pub context: String,
    /// Host where a kubeconfig was found; `None` falls back to the name rule.
    pub control_plane: Option<String>,
}

// D5/D6: Apply target to typed Profiles. Validates via services/validate.rs,
// refreshes an identified profile without replacing user-configured fields.
pub fn apply(
    profiles: &mut Vec<Profile>,
    t: &Target,
    canonicalize: &dyn Fn(&Path) -> Option<PathBuf>,
) -> Result<(String, bool, Vec<String>), String> {
    if !crate::services::validate::is_safe_profile_id(&t.id) {
        return Err(format!("invalid profile id: {}", t.id));
    }
    for h in &t.hosts {
        if !crate::services::validate::is_safe_ssh_identifier(&h.name) {
            return Err(format!("invalid host name: {}", h.name));
        }
        if !crate::services::validate::is_safe_ssh_identifier(&h.address)
            || !crate::services::validate::is_safe_ssh_identifier(&h.user)
        {
            return Err(format!("invalid host user/address for host {}", h.name));
        }
        if let Some(i) = &h.identity_file {
            if !i.is_empty() && !crate::services::validate::is_safe_ssh_identifier(i) {
                return Err(format!("invalid identity file for host {}", h.name));
            }
        }
    }
    if let Some(lr) = &t.local_runtime {
        if !lr.is_safe() {
            return Err(format!("invalid local_runtime instance: {}", lr.instance));
        }
    }

    let existing_idx = profiles
        .iter()
        .position(|p| p.id == t.id)
        .or_else(|| super::legacy::candidate(profiles, t, canonicalize));
    // A profile already bound to this environment (e.g. created in the editor under another id)
    // is updated, keeping its settings. Ambiguity falls through to the collision check.
    let by_source = existing_idx
        .is_none()
        .then(|| {
            let source = t.local_runtime.as_ref()?;
            let mut matches = profiles.iter().enumerate().filter(|(_, p)| {
                p.local_runtime
                    .as_ref()
                    .is_some_and(|s| s.same_environment(source, canonicalize))
            });
            let (idx, _) = matches.next()?;
            matches.next().is_none().then_some(idx)
        })
        .flatten();
    let existing_idx = existing_idx.or(by_source);

    // R1: If a DIFFERENT profile already uses the same address+port, REFUSE.
    for (idx, p) in profiles.iter().enumerate() {
        if Some(idx) != existing_idx {
            for h in &p.hosts {
                for new_host in &t.hosts {
                    // Loopback (forwarded ports) is reused by other/recreated VMs: not an identity.
                    if h.address == new_host.address
                        && h.port == new_host.port
                        && !crate::services::inventory::identity::is_loopback_address(&h.address)
                    {
                        return Err(format!(
                            "host address '{}:{}' is already used by existing profile '{}'",
                            h.address, h.port, p.id
                        ));
                    }
                }
            }
        }
    }

    let Some(idx) = existing_idx else {
        let first_cp = t
            .hosts
            .iter()
            .find(|h| t.control_plane.as_ref() == Some(&h.name))
            .or_else(|| {
                t.hosts
                    .iter()
                    .find(|h| crate::services::local_runtime::is_control_plane_name(&h.name))
            })
            .unwrap_or(&t.hosts[0]);
        let profile = Profile {
            id: t.id.clone(),
            name: t.name.clone(),
            hosts: t.hosts.clone(),
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(KubeconfigSource {
                remote_path: t.kubeconfig_path.clone(),
                control_plane: first_cp.name.clone(),
                local_path: format!("~/.clusterdeck/kubeconfigs/{}.yaml", t.id),
                context: t.context.clone(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: vec![],
            local_runtime: t.local_runtime.clone(),
        };
        profiles.push(profile);
        return Ok((t.id.clone(), true, vec![]));
    };

    let profile = &mut profiles[idx];
    let id = profile.id.clone();
    let mut updated = vec![];
    // Colima hosts are named differently by the editor and inventory.
    let lone_host = by_source.is_some() && profile.hosts.len() == 1 && t.hosts.len() == 1;
    for spec in &t.hosts {
        if let Some(h) = profile
            .hosts
            .iter_mut()
            .find(|h| lone_host || h.name == spec.name)
        {
            let changed = h.address != spec.address || h.port != spec.port;
            if changed {
                h.address = spec.address.clone();
                h.port = spec.port;
                updated.push(spec.name.clone());
            }
        } else {
            profile.hosts.push(spec.clone());
            updated.push(spec.name.clone());
        }
    }
    let adopts_source = |s: &&LocalRuntimeSource| {
        id == t.id
            || s.provider == crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Vagrant
    };
    if let Some(instance) = t.local_runtime.as_ref().filter(adopts_source) {
        if profile.local_runtime.is_none() {
            profile.local_runtime = Some(instance.clone());
        }
    }
    Ok((id, false, updated))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::config::AuthMode;

    fn apply(
        profiles: &mut Vec<Profile>,
        t: &Target,
    ) -> Result<(String, bool, Vec<String>), String> {
        super::apply(profiles, t, &|path| path.canonicalize().ok())
    }

    fn target() -> Target {
        let host = |n: &str, ip: &str| Host {
            name: n.into(),
            address: ip.into(),
            port: 22,
            user: "vagrant".into(),
            identity_file: None,
            auth: AuthMode::Key,
        };
        Target {
            vagrant_project_dir: None,
            id: "vagrant-lab-111111".into(),
            name: "lab (Vagrant)".into(),
            hosts: vec![
                host("master-1", "192.168.1.10"),
                host("worker-1", "192.168.1.11"),
            ],
            local_runtime: None,
            kubeconfig_path: "/etc/kubernetes/admin.conf".into(),
            context: "lab".into(),
            control_plane: None,
        }
    }

    #[test]
    fn host_with_a_found_kubeconfig_wins_over_the_name_rule() {
        let mut profiles = vec![];
        let mut t = target();
        t.control_plane = Some("worker-1".into());
        apply(&mut profiles, &t).unwrap();
        assert_eq!(
            profiles[0].kubeconfig.as_ref().unwrap().control_plane,
            "worker-1"
        );
    }

    #[test]
    fn r1_refuses_when_different_profile_already_uses_address_and_port() {
        let mut profiles = vec![Profile {
            id: "vagrant-lab-111111".into(),
            name: "Lab 1".into(),
            hosts: vec![Host {
                name: "master-1".into(),
                address: "192.168.1.10".into(),
                port: 22,
                user: "vagrant".into(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: None,
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: vec![],
            local_runtime: None,
        }];

        let mut t = target();
        t.id = "vagrant-lab-222222".into();
        t.hosts[0].address = "192.168.1.10".into();
        t.hosts[0].port = 22;

        let err = apply(&mut profiles, &t).unwrap_err();
        assert!(err.contains("host address '192.168.1.10:22' is already used by existing profile 'vagrant-lab-111111'"));
    }

    #[test]
    fn loopback_address_port_is_not_a_collision_but_same_id_still_matches() {
        let mut existing = other_profile();
        existing.id = "vagrant-lab-111111".into();
        existing.hosts = vec![Host {
            address: "127.0.0.1".into(),
            port: 2222,
            ..target().hosts[0].clone()
        }];
        let mut profiles = vec![existing];
        let mut t = target();
        t.id = "vagrant-lab-222222".into();
        t.hosts[0].address = "127.0.0.1".into();
        t.hosts[0].port = 2222;
        let (_, created, _) = apply(&mut profiles, &t).unwrap();
        assert!(created);
        assert_eq!(profiles.len(), 2);
        // id-only matching still applies: re-applying the existing id refreshes, never duplicates.
        let mut same = target();
        same.hosts.truncate(1);
        same.hosts[0].address = "127.0.0.1".into();
        same.hosts[0].port = 2222;
        let (_, created, _) = apply(&mut profiles, &same).unwrap();
        assert!(!created);
        assert_eq!(profiles.len(), 2);
    }

    fn other_profile() -> Profile {
        Profile {
            id: "other".into(),
            name: "o".into(),
            hosts: vec![],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: None,
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: vec![],
            local_runtime: None,
        }
    }

    #[test]
    fn creates_profile_and_keeps_others() {
        let mut profiles = vec![other_profile()];
        // worker-1 listed first: master-1 must still be picked as the control plane.
        let mut t = target();
        t.hosts.reverse();
        let (id, created, _) = apply(&mut profiles, &t).unwrap();
        assert_eq!((id.as_str(), created), ("vagrant-lab-111111", true));
        assert_eq!(profiles[0].name, "o");
        let new_profile = profiles.iter().find(|p| p.id == id).unwrap();
        assert_eq!(
            new_profile.kubeconfig.as_ref().unwrap().control_plane,
            "master-1"
        );
    }

    #[test]
    fn existing_profile_only_refreshes_addresses() {
        let mut profiles = vec![];
        apply(&mut profiles, &target()).unwrap();
        profiles[0]
            .trusted_cas
            .push(crate::services::ca_trust::TrustedCa {
                secret_ref: "ns/ca".into(),
                fingerprint_sha256: "a".into(),
                fingerprint_sha1: "b".into(),
                subject_cn: "ca".into(),
                not_after: "x".into(),
                trusted_at: "y".into(),
            });
        let kubeconfig_before = profiles[0].kubeconfig.clone();
        profiles[0].hosts[1].user = "custom".into();
        let mut moved = target();
        moved.hosts[1].address = "192.168.1.99".into();
        // A changed kubeconfig target must not rewrite the user's kubeconfig settings either.
        moved.kubeconfig_path = "/other/path".into();

        let (_, created, updated) = apply(&mut profiles, &moved).unwrap();
        assert!(!created);
        assert_eq!(updated, vec!["worker-1"]);
        assert_eq!(profiles[0].hosts[1].address, "192.168.1.99");
        assert_eq!(profiles[0].hosts[1].user, "custom");
        assert_eq!(profiles[0].trusted_cas[0].subject_cn, "ca");
        assert_eq!(
            serde_json::to_value(&profiles[0].kubeconfig).unwrap(),
            serde_json::to_value(&kubeconfig_before).unwrap()
        );
    }

    #[test]
    fn profile_bound_to_the_same_environment_is_updated_and_keeps_user_settings() {
        use crate::services::config::{HostMapping, LocalRuntimeSource};
        use crate::services::local_runtime_lifecycle::LocalRuntimeProvider;
        let source = LocalRuntimeSource {
            provider: LocalRuntimeProvider::Vagrant,
            instance: "/nonexistent/lab".into(),
        };
        let mut existing = other_profile();
        existing.id = "vagrant-lab".into(); // editor-style id, not the inventory hash id
        existing.hosts = vec![target().hosts[0].clone()];
        existing.gateway_address = Some("203.0.113.10".into());
        existing.host_mapping = HostMapping::LocalDns;
        existing.approved_dns_zones = vec!["lab.internal".into()];
        existing.sso_username_template = Some("lab-{key}".into());
        existing.local_runtime = Some(source.clone());
        let mut profiles = vec![existing];
        let mut t = target();
        t.local_runtime = Some(source);
        t.hosts[0].address = "192.168.1.50".into();

        let (id, created, _) = apply(&mut profiles, &t).unwrap();

        assert_eq!(
            (id.as_str(), created, profiles.len()),
            ("vagrant-lab", false, 1)
        );
        let p = &profiles[0];
        assert_eq!(p.hosts[0].address, "192.168.1.50");
        assert_eq!(p.gateway_address.as_deref(), Some("203.0.113.10"));
        assert_eq!(p.host_mapping, HostMapping::LocalDns);
        assert_eq!(p.approved_dns_zones, vec!["lab.internal"]);
        assert_eq!(p.sso_username_template.as_deref(), Some("lab-{key}"));
    }

    #[test]
    fn rejects_unsafe_values() {
        let mut t = target();
        t.hosts[0].user = "-oProxyCommand=x".into();
        assert!(apply(&mut vec![], &t).is_err());
        let mut t = target();
        t.id = "../x".into();
        assert!(apply(&mut vec![], &t).is_err());
    }
}
