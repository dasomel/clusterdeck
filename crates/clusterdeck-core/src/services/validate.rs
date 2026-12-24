#![allow(dead_code)]

pub fn is_safe_ssh_identifier(s: &str) -> bool {
    !s.is_empty() && !s.starts_with('-') && !s.contains('\n') && !s.contains('\r')
}

pub fn is_safe_profile_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

pub fn is_safe_ip_address(s: &str) -> bool {
    s.parse::<std::net::IpAddr>().is_ok()
}

/// `Profile.sso_username_template`: exactly one `{key}` placeholder, every other character from
/// `[A-Za-z0-9._@-]`, at most 64 bytes. It only shapes a displayed username, never an argv.
pub fn is_safe_sso_username_template(s: &str) -> bool {
    s.len() <= 64
        && s.matches("{key}").count() == 1
        && s.replacen("{key}", "", 1)
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'@' | b'-'))
}

/// `Profile.gateway_address` must be a concrete IP: an unspecified address (`0.0.0.0`, `::`)
/// parses as an IP but would map every endpoint hostname to "any host" in `/etc/hosts`.
pub fn is_safe_gateway_address(s: &str) -> bool {
    s.parse::<std::net::IpAddr>()
        .is_ok_and(|ip| !ip.is_unspecified())
}

/// Sink validator for `open_url_in_browser`: only http(s) URLs with no whitespace or control
/// characters may reach the `open` argv (macOS treats some URL schemes/args specially).
pub fn is_safe_open_url(url: &str) -> bool {
    let trimmed = url.trim();
    (trimmed.starts_with("http://") || trimmed.starts_with("https://"))
        && !trimmed.chars().any(|c| c.is_control() || c == ' ')
}

/// Sink validator for the known_hosts path OpenSSH reports in its "Offending key"/"Add correct
/// host key" stderr lines, before that path is used as an `ssh-keygen -f` argument.
pub fn is_safe_known_hosts_path(path: &str) -> bool {
    if path.is_empty() || path.starts_with('-') {
        return false;
    }
    !path
        .chars()
        .any(|c| c.is_control() || c == '"' || c == '\'')
}

pub fn is_safe_host_domain(s: &str) -> bool {
    if s.is_empty() || s.len() > 253 {
        return false;
    }
    if s.starts_with('.') || s.ends_with('.') || s.contains("..") {
        return false;
    }
    for label in s.split('.') {
        if label.is_empty()
            || label.len() > 63
            || label.starts_with('-')
            || label.ends_with('-')
            || !label.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
        {
            return false;
        }
    }
    true
}

/// Sink validator for Colima/Lima local-runtime instance names before they reach lifecycle argv
/// (`colima start|stop|restart --profile <name>`, `limactl start|stop|shell <name>`) or an
/// osascript Terminal-launch string (`services/process.rs::open_terminal`).
/// Stricter than `is_safe_ssh_identifier`: anchors the whole charset instead of only excluding a
/// leading dash/newlines, since these names are provider-discovered (untrusted) and are embedded
/// both in argv and in an AppleScript string literal.
pub fn is_safe_local_runtime_instance_name(s: &str) -> bool {
    if s.is_empty() || s.len() > 64 {
        return false;
    }
    let mut chars = s.chars();
    let first = chars.next().unwrap();
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    s.chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

/// Sink validator for Docker/Kubernetes context names embedded into a local-runtime Terminal
/// script (`export DOCKER_CONTEXT=...` / `alias kubectl='kubectl --context ...'`). Context names
/// are less constrained than instance names (colons/slashes appear in real cluster ARNs), but
/// must still exclude quotes, whitespace, and shell metacharacters that could break out of the
/// single-quoted alias or the osascript string. Per ADR-0007, a context that fails this check is
/// omitted from the generated script rather than quoted defensively.
pub fn is_safe_shell_context_name(s: &str) -> bool {
    if s.is_empty() || s.len() > 253 {
        return false;
    }
    let mut chars = s.chars();
    let first = chars.next().unwrap();
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    s.chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | ':' | '/' | '@'))
}

/// Sink validator for path segments before joining them to create filesystem paths
/// (e.g. `.vagrant/machines/<name>`, `_lima/<profile>`, `_disks/...`).
/// Rejects path traversal (`..`), current dir (`.`), empty, leading dash, path separators (`/`, `\`),
/// NUL, newlines, and control characters per R5.
pub fn is_safe_path_segment(s: &str) -> bool {
    if s.is_empty() || s.starts_with('-') || s == "." || s == ".." {
        return false;
    }
    if s.contains('/') || s.contains('\\') || s.contains("..") {
        return false;
    }
    if s.chars()
        .any(|c| c.is_control() || c == '\0' || c == '\n' || c == '\r')
    {
        return false;
    }
    true
}

/// Sink validator for `KubeconfigSource.remote_path`, which is interpolated into the remote SSH
/// read command in `kubeconfig.rs::build_candidate_read_cmd`. The whole path is embedded inside
/// a single-quoted shell string (a leading `~/` is expanded via the remote shell's `"$HOME"`;
/// the remainder after it stays single-quoted like every other candidate) -- in POSIX shells
/// (bash/zsh/dash), single quotes make every character literal except `'` itself, with no
/// escape mechanism at all, so spaces and non-ASCII directory names are shell-safe there. Rejects:
///
/// - a literal `'` -- ends the quoted string early on every shell.
/// - a literal `\` -- inert inside single quotes in bash/zsh/dash/tcsh, but fish's single quotes
///   DO recognize `\'` and `\\` as escapes (unlike POSIX shells), so a path ending in `\`
///   immediately before the wrapping `'` swallows that quote as escaped-literal instead of
///   closing the string, letting the remainder of `build_candidate_read_cmd`'s template (the
///   `2>/dev/null || cat '...'` that follows) be reinterpreted as attacker-influenced shell
///   content once a later `'` finally closes it. The remote login shell is user-configured and
///   not something this app controls, so this is rejected unconditionally rather than only when
///   fish is detected.
/// - a literal `!` -- inert in POSIX shells and in a non-interactive csh/tcsh `-c` invocation,
///   but tcsh's `!` history expansion is a known footgun in some interactive/sourced modes,
///   and no realistic kubeconfig path needs it -- rejected out of caution, not because it is
///   proven reachable via `ssh host 'command'` today.
/// - control characters (including newline and NUL).
/// - `..` path segments (traversal).
/// - anything that isn't an absolute path or a `~/`-prefixed one (deliberately not `~user/`:
///   `build_candidate_read_cmd` only special-cases the exact `~/` prefix).
///
/// An EMPTY `remote_path` is intentionally treated as safe: it means "no configured path", so
/// `fetch_remote_kubeconfig_content` falls straight through to the built-in candidate list --
/// this must never be what makes `validate_profile` drop an otherwise-valid profile at load
/// time. User-facing rejection of a non-empty-but-unsafe path happens at
/// `store::upsert_profile` (the save/persistence boundary), not here in `validate_profile`.
pub fn is_safe_remote_path(s: &str) -> bool {
    if s.is_empty() {
        return true;
    }
    if s.len() > 4096 {
        return false;
    }
    let rest = match s.strip_prefix("~/").or_else(|| s.strip_prefix('/')) {
        Some(r) => r,
        None => return false,
    };
    if rest.is_empty() {
        return false;
    }
    if rest
        .chars()
        .any(|c| matches!(c, '\'' | '\\' | '!') || c.is_control())
    {
        return false;
    }
    if rest.split('/').any(|segment| segment == "..") {
        return false;
    }
    true
}

/// Validates the fields that reach privileged sinks (SSH argv, `~/.ssh/config`, `/etc/hosts`, a
/// generated file path). Deliberately does NOT validate `KubeconfigSource.remote_path` -- this
/// function is also used by `store::load_profiles` to filter profiles loaded from disk, and a
/// remote_path that predates a stricter rule (or was hand-edited) must never make a previously
/// saved, otherwise-valid profile silently disappear from the list and then get deleted on the
/// next save. `remote_path` is instead validated at `store::upsert_profile` (the save boundary,
/// where a rejection surfaces as a user-facing error) and re-checked defensively at the fetch
/// sink (`kubeconfig.rs::fetch_remote_kubeconfig_content`).
pub fn validate_profile(profile: &crate::services::config::Profile) -> Result<(), String> {
    if !is_safe_profile_id(&profile.id) {
        return Err(format!("invalid profile id: {}", profile.id));
    }
    for host in &profile.hosts {
        if !is_safe_ssh_identifier(&host.name) {
            return Err(format!("invalid host name: {}", host.name));
        }
        if !is_safe_ssh_identifier(&host.user) || !is_safe_ssh_identifier(&host.address) {
            return Err(format!("invalid host user/address for host {}", host.name));
        }
        if let Some(identity) = &host.identity_file {
            if !identity.is_empty() && (!is_safe_ssh_identifier(identity)) {
                return Err(format!("invalid identity_file for host {}", host.name));
            }
        }
    }
    if let Some(bastion) = &profile.bastion {
        if !is_safe_ssh_identifier(&bastion.name) {
            return Err(format!("invalid bastion name: {}", bastion.name));
        }
        if !is_safe_ssh_identifier(&bastion.user) || !is_safe_ssh_identifier(&bastion.address) {
            return Err("invalid bastion user/address".to_string());
        }
        if let Some(identity) = &bastion.identity_file {
            if !identity.is_empty() && !is_safe_ssh_identifier(identity) {
                return Err("invalid bastion identity_file".to_string());
            }
        }
    }
    if let Some(gateway) = &profile.gateway_address {
        // Becomes the IP column of /etc/hosts lines, so it must be a bare IP (no whitespace,
        // comments or newlines that could inject extra hosts entries).
        if !is_safe_gateway_address(gateway) {
            return Err(format!("invalid gateway_address: {gateway}"));
        }
    }
    if let Some(template) = &profile.sso_username_template {
        if !is_safe_sso_username_template(template) {
            return Err(format!("invalid sso_username_template: {template}"));
        }
    }
    if let Some(local_runtime) = &profile.local_runtime {
        // Same validator lifecycle actions use before embedding an instance name in
        // `colima`/`limactl` argv or an osascript string (services/local_runtime_lifecycle.rs) --
        // this field reaches the same detect_colima/detect_lima calls via
        // refresh_local_runtime_endpoint, so it needs the same charset guarantee.
        if !local_runtime.is_safe() {
            return Err(format!(
                "invalid local_runtime instance: {}",
                local_runtime.instance
            ));
        }
    }
    Ok(())
}

/// Private-use / reserved TLDs a ClusterDeck local-DNS zone may end in (ADR-0011 D3, plan R4).
/// A zone is served authoritatively, which hides real DNS below it, so it must never be a
/// public name a cluster tenant could pick (e.g. an ingress host `github.com`). Widening this
/// list is an ADR change.
pub const PRIVATE_ZONE_TLDS: [&str; 7] = [
    "internal",
    "test",
    "example",
    "local",
    "home.arpa",
    "localhost",
    "invalid",
];

/// Sink validator for a local-DNS zone that may become an `/etc/resolver/<zone>` file name and
/// an authoritative zone: a safe lowercase host domain with at least three labels that ends in
/// one of `PRIVATE_ZONE_TLDS` (the TLD itself or a two-label private suffix never qualifies).
pub fn is_allowed_private_zone(zone: &str) -> bool {
    if zone != zone.to_ascii_lowercase() || !is_safe_host_domain(zone) {
        return false;
    }
    let labels = zone.split('.').count();
    labels >= 3
        && PRIVATE_ZONE_TLDS
            .iter()
            .any(|tld| zone.ends_with(&format!(".{tld}")))
}

/// Parent domain of node aliases (`<host>.<profile>.<domain>`) and per-profile alias zones
/// (`<label>.<domain>`). Single source of truth (D1, issue #119).
///
/// D5: `.internal`, not `.local` — a negative lookup under mDNS `.local` stalls ~5 s on macOS
/// (mDNSResponder waits on multicast after the unicast NXDOMAIN; SOA-in-authority did not help,
/// measured). `.internal` is ICANN-reserved for private use and answers NXDOMAIN in ~1-2 ms.
pub const NODE_ALIAS_DOMAIN: &str = "clusterdeck.internal";
/// Pre-rename domain. Never emitted any more; kept so it stays reserved (a user must not approve
/// it as a zone) and so stale hosts-block lines can be recognised and dropped (D3).
pub const LEGACY_NODE_ALIAS_DOMAIN: &str = "clusterdeck.local";

fn is_under_domain(name: &str, domain: &str) -> bool {
    name == domain
        || name
            .strip_suffix(domain)
            .is_some_and(|rest| rest.ends_with('.'))
}

/// D2: both the current and the legacy alias domain (and everything under them) are reserved
/// for the implicit per-profile node-alias zones; users may not approve them as a zone.
pub fn is_reserved_clusterdeck_zone(zone: &str) -> bool {
    is_under_domain(zone, NODE_ALIAS_DOMAIN) || is_under_domain(zone, LEGACY_NODE_ALIAS_DOMAIN)
}

/// True when `host` is a ClusterDeck-generated node alias for `profile_id`, under either the
/// current or the legacy domain (D3: legacy lines must not be carried over as endpoints).
pub fn is_node_alias_host(host: &str, profile_id: &str) -> bool {
    [NODE_ALIAS_DOMAIN, LEGACY_NODE_ALIAS_DOMAIN]
        .iter()
        .any(|d| host.ends_with(&format!(".{profile_id}.{d}")))
}

/// DNS label for a profile's node-alias zone `<label>.clusterdeck.internal` (plan R5): profile ids
/// may contain `_` and run to 64 chars, which DNS labels may not. `None` when nothing usable is
/// left; callers must also reject two profiles that map to the same label.
pub fn profile_dns_label(profile_id: &str) -> Option<String> {
    if !is_safe_profile_id(profile_id) {
        return None;
    }
    let mapped: String = profile_id
        .to_ascii_lowercase()
        .chars()
        .map(|c| if c == '_' { '-' } else { c })
        .collect();
    let trimmed: String = mapped.trim_matches('-').chars().take(63).collect();
    let trimmed = trimmed.trim_end_matches('-').to_string();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// Sink validator for Kubernetes DNS-1123 labels (`namespace`, `Service`, and `Secret` names
/// passed to `kubectl auth can-i get secret/<name> -n <ns>` and `kubectl get secret <name> -n <ns>`
/// per ADR-0014 D3/D5): 1..=63 characters, lowercase ASCII alphanumeric or `'-'`, starting and
/// ending with an alphanumeric character.
pub fn is_safe_k8s_dns_label(s: &str) -> bool {
    if s.is_empty() || s.len() > 63 {
        return false;
    }
    let bytes = s.as_bytes();
    let first = bytes[0];
    let last = bytes[bytes.len() - 1];
    if !(first.is_ascii_lowercase() || first.is_ascii_digit())
        || !(last.is_ascii_lowercase() || last.is_ascii_digit())
    {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'-')
}

/// Sink validator for a Secret `data` key (`secretKeyRef.key` read from a workload spec, so
/// untrusted): 1..=253 characters of `[-._a-zA-Z0-9]`, and not `.`/`..`.
pub fn is_safe_k8s_secret_key(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 253
        && s != "."
        && s != ".."
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

/// Shape of a Vagrant project directory on the delete path (ADR-0012 D12): absolute and free of
/// control characters. Existence, canonicalization and the `Vagrantfile` check are filesystem
/// work done by `local_runtime_delete_plan`.
pub fn is_plain_vagrant_project_dir(dir: &str) -> bool {
    dir.starts_with('/') && dir.len() <= 1024 && !dir.chars().any(char::is_control)
}

/// Project directory accepted from `profiles.yaml`, where it later makes Vagrant evaluate that
/// directory's `Vagrantfile`: plain, no `..`, and already canonical if it exists (no symlinks).
pub fn is_safe_vagrant_project_dir(dir: &str) -> bool {
    let path = std::path::Path::new(dir);
    is_plain_vagrant_project_dir(dir)
        && !path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        && path.canonicalize().map_or(true, |c| c == path)
}

/// Vagrant machine ids are short lowercase hex strings; anything beyond ASCII alphanumerics is
/// refused before reaching `vagrant destroy`/`ssh-config` argv. Deliberately stricter than
/// `is_safe_ssh_identifier` since ids come from untrusted `global-status` output.
pub fn is_safe_vagrant_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::services::config::{AuthMode, BootstrapPolicy, Host, Profile};

    #[test]
    fn vagrant_project_dir_must_be_canonical_when_it_exists() {
        let root = std::env::temp_dir().join(format!("cd-vg-canon-{}", std::process::id()));
        std::fs::create_dir_all(root.join("real")).unwrap();
        let root = root.canonicalize().unwrap();
        let link = root.join("link");
        let _ = std::fs::remove_file(&link);
        std::os::unix::fs::symlink(root.join("real"), &link).unwrap();
        assert!(is_safe_vagrant_project_dir(
            root.join("real").to_str().unwrap()
        ));
        assert!(!is_safe_vagrant_project_dir(link.to_str().unwrap()));
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn is_safe_ssh_identifier_rejects_newlines_and_dashes() {
        assert!(!is_safe_ssh_identifier(""));
        assert!(!is_safe_ssh_identifier("-oProxyCommand=evil"));
        assert!(!is_safe_ssh_identifier("user\nHost evil"));
        assert!(!is_safe_ssh_identifier("user\rHost evil"));
        assert!(is_safe_ssh_identifier("root"));
        assert!(is_safe_ssh_identifier("192.168.1.1"));
    }

    #[test]
    fn is_safe_profile_id_rejects_path_traversal() {
        assert!(!is_safe_profile_id("../../etc"));
        assert!(!is_safe_profile_id(""));
        assert!(is_safe_profile_id("cka-lab"));
        assert!(is_safe_profile_id("cka_lab_1"));
    }

    #[test]
    fn validate_profile_rejects_newline_in_host_name() {
        let mut profile = Profile {
            id: "cka-lab".into(),
            name: "CKA Lab".into(),
            hosts: vec![Host {
                name: "m1\nHost evil".into(),
                address: "192.168.1.10".into(),
                port: 22,
                user: "root".into(),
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
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        assert!(validate_profile(&profile).is_err());

        profile.hosts[0].name = "m1".into();
        profile.bastion = Some(crate::services::config::Bastion {
            name: "bastion\nHost evil".into(),
            address: "10.0.0.1".into(),
            port: 22,
            user: "root".into(),
            identity_file: None,
        });
        assert!(validate_profile(&profile).is_err());
    }

    #[test]
    fn validate_profile_rejects_newline_in_host_address_and_accepts_valid() {
        let valid_profile = Profile {
            id: "cka-lab".into(),
            name: "CKA Lab".into(),
            hosts: vec![Host {
                name: "m1".into(),
                address: "192.168.1.10".into(),
                port: 22,
                user: "root".into(),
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
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        assert!(validate_profile(&valid_profile).is_ok());

        let mut invalid_profile = valid_profile.clone();
        invalid_profile.hosts[0].address = "192.168.1.10\nHost evil".into();
        assert!(validate_profile(&invalid_profile).is_err());
    }

    #[test]
    fn is_safe_remote_path_accepts_conventional_kubeconfig_paths() {
        assert!(is_safe_remote_path("/etc/kubernetes/admin.conf"));
        assert!(is_safe_remote_path("/etc/rancher/k3s/k3s.yaml"));
        assert!(is_safe_remote_path("/etc/rancher/rke2/rke2.yaml"));
        assert!(is_safe_remote_path("/var/lib/k0s/pki/admin.conf"));
        assert!(is_safe_remote_path("~/.kube/config"));
        assert!(is_safe_remote_path(
            "/var/lib/microk8s/credentials/client.config"
        ));
        assert!(is_safe_remote_path("/home/user-1/my.kube_config:v2"));
        // empty means "unconfigured" (falls through to built-in candidates), not unsafe.
        assert!(is_safe_remote_path(""));
    }

    #[test]
    fn is_safe_remote_path_accepts_spaces_and_non_ascii_since_it_is_single_quoted() {
        // The whole path is embedded inside a single-quoted shell string, so anything except a
        // literal `'` is shell-safe -- spaces and non-ASCII (e.g. Korean) directory names must
        // be accepted, not just the conservative ASCII charset an earlier version required.
        assert!(is_safe_remote_path("/mnt/my cluster/admin.conf"));
        assert!(is_safe_remote_path("~/내 클러스터/config"));
        assert!(is_safe_remote_path("/etc/쿠버네티스/admin.conf"));
    }

    #[test]
    fn is_safe_remote_path_rejects_each_unsafe_class() {
        // not absolute / not ~-prefixed
        assert!(!is_safe_remote_path("relative/path"));
        assert!(!is_safe_remote_path("etc/kubernetes/admin.conf"));
        assert!(!is_safe_remote_path("~user/admin.conf"));
        // bare root or bare "~/" with nothing after
        assert!(!is_safe_remote_path("/"));
        assert!(!is_safe_remote_path("~/"));
        // path traversal
        assert!(!is_safe_remote_path("/etc/../etc/shadow"));
        assert!(!is_safe_remote_path("~/../../etc/passwd"));
        // a literal single quote would end the quoted shell string early
        assert!(!is_safe_remote_path("/tmp/'; rm -rf ~ #"));
        assert!(!is_safe_remote_path("/tmp/it's/admin.conf"));
        // a trailing backslash is inert in bash/zsh/dash single quotes, but fish's single
        // quotes DO recognize `\'` as an escaped literal quote, so this breaks out of the
        // quoting on a fish remote login shell (regression: exact payload from review).
        assert!(!is_safe_remote_path("/a; touch /tmp/pwn #\\"));
        assert!(!is_safe_remote_path("/tmp/a\\b"));
        // tcsh history expansion is a footgun in some modes; no real kubeconfig path needs `!`.
        assert!(!is_safe_remote_path("/tmp/a!b"));
        // control characters
        assert!(!is_safe_remote_path("/tmp/a\tb"));
        assert!(!is_safe_remote_path("/tmp/a\nb"));
        assert!(!is_safe_remote_path("/tmp/a\rb"));
        assert!(!is_safe_remote_path("/tmp/a\0b"));
        // oversized
        assert!(!is_safe_remote_path(&format!("/{}", "a".repeat(4096))));
    }

    #[test]
    fn validate_profile_does_not_check_kubeconfig_remote_path() {
        // validate_profile is also used by store::load_profiles to filter profiles loaded from
        // disk; an unsafe/legacy remote_path must never make it reject (and thus drop) an
        // otherwise-valid profile. remote_path is validated separately at store::upsert_profile
        // (the save boundary) and defensively at the fetch sink.
        let profile = Profile {
            id: "cka-lab".into(),
            name: "CKA Lab".into(),
            hosts: vec![Host {
                name: "m1".into(),
                address: "192.168.1.10".into(),
                port: 22,
                user: "root".into(),
                identity_file: None,
                auth: AuthMode::Key,
            }],
            bastion: None,
            bootstrap: BootstrapPolicy::default(),
            kubeconfig: Some(crate::services::config::KubeconfigSource {
                remote_path: "/tmp/'; rm -rf ~ #".into(),
                control_plane: "m1".into(),
                local_path: "".into(),
                context: "cka-lab".into(),
            }),
            host_mapping: crate::services::config::HostMapping::Off,
            approved_dns_zones: Vec::new(),
            gateway_address: None,
            sso_username_template: None,
            trusted_cas: Vec::new(),
            local_runtime: None,
        };
        assert!(validate_profile(&profile).is_ok());
    }

    #[test]
    fn is_safe_open_url_accepts_http_https_and_rejects_unsafe_urls() {
        assert!(is_safe_open_url("https://example.com"));
        assert!(is_safe_open_url("http://example.com/path?x=1"));
        assert!(!is_safe_open_url("ftp://example.com"));
        assert!(!is_safe_open_url("javascript:alert(1)"));
        assert!(!is_safe_open_url("https://example.com/a b"));
        assert!(!is_safe_open_url("https://example.com\nHost: evil"));
        assert!(!is_safe_open_url("https://example.com\revil"));
        assert!(!is_safe_open_url("https://example.com/\ta"));
        assert!(!is_safe_open_url("https://example.com/\0a"));
        assert!(!is_safe_open_url("https://example.com/\x1b[0m"));
        // trim() strips only edge whitespace; an embedded control char still rejects.
        assert!(!is_safe_open_url("https://exa\x07mple.com"));
    }

    #[test]
    fn is_safe_known_hosts_path_rejects_dash_prefix_and_control_chars() {
        assert!(is_safe_known_hosts_path("/Users/m/.ssh/known_hosts"));
        assert!(!is_safe_known_hosts_path(""));
        assert!(!is_safe_known_hosts_path("-oProxyCommand=evil"));
        assert!(!is_safe_known_hosts_path("/tmp/evil\"; rm -rf /"));
        assert!(!is_safe_known_hosts_path("/tmp/evil\nHost x"));
    }

    #[test]
    fn is_safe_gateway_address_rejects_unspecified_and_non_ips() {
        assert!(is_safe_gateway_address("203.0.113.10"));
        assert!(is_safe_gateway_address("2001:db8::1"));
        assert!(!is_safe_gateway_address("0.0.0.0"));
        assert!(!is_safe_gateway_address("::"));
        assert!(!is_safe_gateway_address("203.0.113.10\nevil"));
    }

    #[test]
    fn is_safe_ip_address_validates_ipv4_and_ipv6() {
        assert!(is_safe_ip_address("192.168.77.10"));
        assert!(is_safe_ip_address("10.0.0.1"));
        assert!(is_safe_ip_address("::1"));
        assert!(is_safe_ip_address("2001:db8::1"));
        assert!(!is_safe_ip_address(""));
        assert!(!is_safe_ip_address("not-an-ip"));
        assert!(!is_safe_ip_address("192.168.1.1\nevil"));
        assert!(!is_safe_ip_address("192.168.1.1 80"));
    }

    #[test]
    fn is_safe_local_runtime_instance_name_boundary_cases() {
        assert!(is_safe_local_runtime_instance_name("default"));
        assert!(is_safe_local_runtime_instance_name("nqa-node2"));
        assert!(is_safe_local_runtime_instance_name("my.instance_1"));
        assert!(!is_safe_local_runtime_instance_name(""));
        assert!(!is_safe_local_runtime_instance_name("../../etc"));
        assert!(!is_safe_local_runtime_instance_name("has space"));
        assert!(!is_safe_local_runtime_instance_name("has\"quote"));
        assert!(!is_safe_local_runtime_instance_name("a;b"));
        assert!(!is_safe_local_runtime_instance_name("-oProxyCommand=evil"));
        assert!(!is_safe_local_runtime_instance_name(".leading-dot"));
        assert!(!is_safe_local_runtime_instance_name(&"a".repeat(65)));
    }

    #[test]
    fn vagrant_validators_boundary_cases() {
        assert!(is_safe_vagrant_id("f4f4176"));
        assert!(is_safe_vagrant_id("abc123DEF"));
        assert!(!is_safe_vagrant_id(""));
        assert!(!is_safe_vagrant_id("--help"));
        assert!(!is_safe_vagrant_id("ab;c1"));
        assert!(!is_safe_vagrant_id("a b"));
        assert!(!is_safe_vagrant_id(&"a".repeat(65)));
        assert!(is_safe_vagrant_project_dir("/home/u/proj"));
        assert!(!is_safe_vagrant_project_dir(""));
        assert!(!is_safe_vagrant_project_dir("proj"));
        assert!(!is_safe_vagrant_project_dir("./proj"));
        assert!(!is_safe_vagrant_project_dir("/a\nb"));
        assert!(!is_safe_vagrant_project_dir("/home/u/../proj"));
        assert!(!is_safe_vagrant_project_dir("/nonexistent/.."));
        assert!(!is_safe_vagrant_project_dir(&format!(
            "/{}",
            "a".repeat(1024)
        )));
    }

    #[test]
    fn is_safe_shell_context_name_boundary_cases() {
        assert!(is_safe_shell_context_name("colima"));
        assert!(is_safe_shell_context_name("colima-nqa-node2"));
        assert!(is_safe_shell_context_name(
            "arn:aws:eks:us-east-1:123456789012:cluster/my-cluster"
        ));
        assert!(!is_safe_shell_context_name(""));
        assert!(!is_safe_shell_context_name("has space"));
        assert!(!is_safe_shell_context_name("has'quote"));
        assert!(!is_safe_shell_context_name("has\"quote"));
        assert!(!is_safe_shell_context_name("a;rm -rf /"));
        assert!(!is_safe_shell_context_name("-oProxyCommand=evil"));
        assert!(!is_safe_shell_context_name("-foo"));
    }

    #[test]
    fn is_safe_host_domain_validates_rfc1123() {
        assert!(is_safe_host_domain("trino.local.beluga.internal"));
        assert!(is_safe_host_domain("api.example.com"));
        assert!(is_safe_host_domain("my-cluster-1.internal"));
        assert!(is_safe_host_domain("localhost"));
        assert!(!is_safe_host_domain(""));
        assert!(!is_safe_host_domain("*.example.com"));
        assert!(!is_safe_host_domain(".example.com"));
        assert!(!is_safe_host_domain("example.com."));
        assert!(!is_safe_host_domain("example..com"));
        assert!(!is_safe_host_domain("-bad.domain"));
        assert!(!is_safe_host_domain("bad-.domain"));
        assert!(!is_safe_host_domain("bad\nhost.internal"));
        assert!(!is_safe_host_domain("bad host.internal"));
        assert!(!is_safe_host_domain("bad/host.internal"));
    }

    #[test]
    fn validate_profile_rejects_unsafe_local_runtime_instance_and_accepts_safe_one() {
        let mut profile = Profile {
            id: "colima-default".into(),
            name: "default (Colima)".into(),
            hosts: vec![Host {
                name: "colima-vm".into(),
                address: "127.0.0.1".into(),
                port: 56260,
                user: "root".into(),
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
            trusted_cas: Vec::new(),
            local_runtime: Some(crate::services::config::LocalRuntimeSource {
                provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
                instance: "default".into(),
            }),
        };
        assert!(validate_profile(&profile).is_ok());

        profile.local_runtime = Some(crate::services::config::LocalRuntimeSource {
            provider: crate::services::local_runtime_lifecycle::LocalRuntimeProvider::Colima,
            instance: "-oProxyCommand=evil".into(),
        });
        let err = validate_profile(&profile).unwrap_err();
        assert!(err.contains("invalid local_runtime instance"));
    }

    #[test]
    fn is_safe_path_segment_boundary_cases() {
        assert!(is_safe_path_segment("default"));
        assert!(is_safe_path_segment("master-1"));
        assert!(is_safe_path_segment("vmware_desktop"));
        assert!(is_safe_path_segment("disk.vmdk"));
        assert!(!is_safe_path_segment(""));
        assert!(!is_safe_path_segment("."));
        assert!(!is_safe_path_segment(".."));
        assert!(!is_safe_path_segment("sub/dir"));
        assert!(!is_safe_path_segment("sub\\dir"));
        assert!(!is_safe_path_segment("../etc"));
        assert!(!is_safe_path_segment("-leading-dash"));
        assert!(!is_safe_path_segment("has\0null"));
        assert!(!is_safe_path_segment("has\nnewline"));
        assert!(!is_safe_path_segment("has\rreturn"));
    }

    #[test]
    fn allowed_private_zone_requires_private_tld_and_three_labels() {
        assert!(is_allowed_private_zone("local.example.internal"));
        assert!(is_allowed_private_zone("lab.clusterdeck.internal"));
        assert!(is_allowed_private_zone("lab.clusterdeck.local"));
        assert!(is_allowed_private_zone("a.b.home.arpa"));
        assert!(!is_allowed_private_zone("example.internal"));
        assert!(!is_allowed_private_zone("internal"));
        assert!(!is_allowed_private_zone("apps.github.com"));
        assert!(!is_allowed_private_zone("evil.internal.com"));
        assert!(!is_allowed_private_zone("Upper.example.internal"));
        assert!(!is_allowed_private_zone("bad_label.example.internal"));
        assert!(!is_allowed_private_zone("../x.internal"));
    }

    #[test]
    fn reserved_zone_covers_current_and_legacy_domain() {
        for z in [
            "clusterdeck.internal",
            "x.clusterdeck.internal",
            "clusterdeck.local",
            "x.clusterdeck.local",
            "a.b.clusterdeck.local",
        ] {
            assert!(is_reserved_clusterdeck_zone(z), "{z}");
        }
        for z in [
            "notclusterdeck.local",
            "lab.example.internal",
            "clusterdeck.com",
        ] {
            assert!(!is_reserved_clusterdeck_zone(z), "{z}");
        }
    }

    #[test]
    fn node_alias_host_matches_both_domains_for_same_profile_only() {
        assert!(is_node_alias_host("m1.lab.clusterdeck.internal", "lab"));
        assert!(is_node_alias_host("m1.lab.clusterdeck.local", "lab"));
        assert!(!is_node_alias_host("m1.other.clusterdeck.local", "lab"));
        assert!(!is_node_alias_host("api.lab.example.internal", "lab"));
    }

    #[test]
    fn profile_dns_label_maps_ids_to_valid_labels() {
        assert_eq!(
            profile_dns_label("kakao_beluga").as_deref(),
            Some("kakao-beluga")
        );
        assert_eq!(profile_dns_label("Lab").as_deref(), Some("lab"));
        assert_eq!(profile_dns_label("_x_").as_deref(), Some("x"));
        assert_eq!(profile_dns_label("___"), None);
        assert_eq!(profile_dns_label("a/b"), None);
        assert_eq!(
            profile_dns_label(&"a".repeat(64)).map(|l| l.len()),
            Some(63)
        );
    }

    #[test]
    fn is_safe_k8s_dns_label_boundary_cases() {
        assert!(is_safe_k8s_dns_label("a"));
        assert!(is_safe_k8s_dns_label("9"));
        assert!(is_safe_k8s_dns_label("argocd"));
        assert!(is_safe_k8s_dns_label("argocd-initial-admin-secret"));
        assert!(is_safe_k8s_dns_label("kube-prom-stack-grafana"));
        assert!(is_safe_k8s_dns_label(&"a".repeat(63)));
        assert!(!is_safe_k8s_dns_label(""));
        assert!(!is_safe_k8s_dns_label(&"a".repeat(64)));
        assert!(!is_safe_k8s_dns_label("-leading"));
        assert!(!is_safe_k8s_dns_label("trailing-"));
        assert!(!is_safe_k8s_dns_label("-"));
        assert!(!is_safe_k8s_dns_label("UpperCase"));
        assert!(!is_safe_k8s_dns_label("with_underscore"));
        assert!(!is_safe_k8s_dns_label("with.dot"));
        assert!(!is_safe_k8s_dns_label("ns/name"));
        assert!(!is_safe_k8s_dns_label("--context=evil"));
        assert!(!is_safe_k8s_dns_label("bad\nlabel"));
    }

    #[test]
    fn is_safe_k8s_secret_key_boundary_cases() {
        for ok in [
            "password",
            "admin-password",
            "HARBOR_ADMIN_PASSWORD",
            "a.b_c-1",
            ".dockercfg",
        ] {
            assert!(is_safe_k8s_secret_key(ok), "{ok}");
        }
        for bad in [
            "",
            ".",
            "..",
            "a/b",
            "a b",
            "a\nb",
            "a;b",
            "ü",
            &"a".repeat(254),
        ] {
            assert!(!is_safe_k8s_secret_key(bad), "{bad:?}");
        }
    }
}
