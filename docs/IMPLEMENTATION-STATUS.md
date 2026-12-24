# Implementation Status

Last updated: 2026-12-24 against the default branch (`5f26e91`) after release 0.10.0 (2026-12-22). The 0.10.0 entry was checked against the source; earlier entries were last verified 2026-12-11 (`993c07a`).

This file records current default-branch behavior, not future product direction.

## Implemented

- macOS-first native desktop application: a SwiftUI shell over a pure-Rust core (`crates/clusterdeck-core`, UniFFI boundary in `crates/clusterdeck-ffi`, ADR-0016) with Rust-owned process/filesystem/network-sensitive operations.
- Profile-oriented discovery and connection workflow for frequently recreated VM/Kubernetes environments.
- SSH key/bootstrap and alias handling, Bastion/ProxyJump support, remote kubeconfig retrieval/normalization, and Kubernetes connectivity verification paths.
- Central `CommandRunner` abstraction for process execution and defensive validation for profile identifiers/SSH sinks.
- Managed-file boundaries for SSH configuration, kubeconfig-related state, and optional `/etc/hosts` edits rather than overwriting user-owned files wholesale.
- Credential rules including `sshpass -e`/environment handling and no private-key contents exposed to the frontend.
- OpenForge reduced local-tool execution-security profile requiring exact resolved-operation approval before any future autonomous mutation surface.
- On-demand local VM detection (Colima/Lima/Vagrant) that prefills the Profile editor form; detected state is held in editor component state only and never persisted unless the user saves the profile (see ADR-0005).
- Kubernetes API endpoint discovery (APISIX/Ingress/Istio/Gateway API/Service) used to normalize a fetched kubeconfig's server endpoint, plus a status banner UI surfaced on the default, kubeconfig-manager, and profile-editor views.
- Private cluster CA discovery (Ingress/ApisixTls → Secret `ca.crt`) with per-CA New/Trusted/Rotated status, trust/replace/remove actions against the macOS login keychain via `security(1)`, and a cross-profile list on the Kubeconfig screen's Trusted CAs tab (see ADR-0006).
- CA/leaf certificate health warnings surfaced per discovered CA: an EKU extension present without `serverAuth` or `anyExtendedKeyUsage` (no EKU extension at all is not flagged), leaf/CA expiry (14-day/30-day thresholds, with a distinct already-expired message), SAN not covering a discovered host, and structurally invalid CA (missing CA:TRUE/keyCertSign).
- Remote kubeconfig fetch reads over SSH exec (`sudo cat`, falling back to `cat`) instead of shelling out to `scp`, removing the local temp-file permission window (#23).
- TLS certificate verification on the curl Kubernetes API fallback path (used when `kubectl` itself fails, e.g. macOS Sequoia Local Network Privacy): verifies against the kubeconfig's CA data via `--cacert`, or curl's system trust store when no CA data is present — never `-k`/`--insecure` (#24).
- Local runtime discovery dashboard: architecture/CPU/memory/disk and VM address display, plus Docker context association for Colima/Lima instances, in the Local Runtime panel on the Infrastructure screen (#14 Phase 1).
- Local runtime lifecycle actions for Colima/Lima instances (Start/Stop/Restart, open VM shell, open a host-side shell scoped to the instance's Docker/kube context, copy runtime info): a `LocalRuntimeProvider` enum dispatch, a fresh-discovery re-check before every action, a per-instance concurrency guard rejecting a second in-flight Start/Stop/Restart, and Stop/Restart confirmation modals in the Local Runtime panel (#14 Phase 2, see ADR-0007). Verified against a real `colima` instance (`nqa-node2`): Stopped → Start → confirmed Running → Stop → confirmed Stopped.
- `clusterdeck-connection-workflow` Agent Skill re-verified via a fresh-session replay against a real target; `openforge-maturity` is `verified` again (#22).
- Explicit per-host SSH authentication mode (`key`, the default, or `password`): password mode uses `sshpass -e`/`SSHPASS` consistently across Connect, Test Connection, and kubeconfig fetch, omits `BatchMode=yes` (which would block the password prompt) while keeping `StrictHostKeyChecking=accept-new`, and keeps the password ephemeral in frontend state only. Profile YAML written before this field existed deserializes unchanged as `key` (#26).
- Built-in local DNS (`host_mapping: local_dns`) using a user LaunchAgent authoritative loopback responder (`127.0.0.1:15353`) and per-zone `/etc/resolver` files for node aliases and approved private ingress zones, resolving macOS Safari/URLSession resolution divergence without recurring `/etc/hosts` privileged writes. Node aliases and per-profile zones use `*.clusterdeck.internal` since 0.6.0; legacy owned `.local` mappings are removed on apply. The responder candidate must pass a five-second `--dns-responder-selftest` before installation (0.6.1; the self-test comparison was fixed in 0.7.1). At startup the app waits up to 30 s for the DNS agent before treating it as dead (0.7.0). See [ADR-0011](adr/0011-built-in-local-dns.md) and [Local DNS Guide](LOCAL-DNS.md).

- (0.7.0) Launch-time update check and **ClusterDeck → Check for Updates…** menu item: one unauthenticated GET to GitHub Releases per launch; newer stable releases open in the browser for manual installation (see [ADR-0013](adr/0013-update-check.md)).
- SSH known-host pruning is serialized process-wide; non-default ports prune only `[address]:port` entries.
- VMware Vagrant accepts an absolute `.vmx` machine ID only when contained in its machine directory; VMware host address selection prefers static IP, then private IP probed through the SSH-config endpoint, then SSH-config address. Legacy `vagrant-<project>` profiles are adopted only under exact host-name/project-local key evidence ([ADR-0008](adr/0008-vm-inventory-environment-source.md) amendment).
- User-initiated Merge of a profile's kubeconfig into `~/.kube/config` (only that profile's entries; the file is backed up first by default), and an automatic re-merge after Connect/verify when that profile is already present there.
- (0.7.0) Every panel card can be collapsed; the open/closed state is remembered per card.
- (0.8.0–0.8.2) Reveal login for discovered service endpoints (Argo CD, Grafana, Keycloak, Harbor, Gitea, Superset), gated by the user's own RBAC (`kubectl auth can-i`, impersonation refused), held in memory only and cleared after 60 s; the admin Secret is resolved from the backend workload's env, and Keycloak realm users are listed for SSO-protected apps (see [ADR-0014](adr/0014-service-login-credentials.md)).
- (0.8.0) The `/usr/bin/curl` fallback for API lookups ignores `~/.curlrc`, passes the bearer token in an owner-only header file instead of argv, and fails closed on an unusable CA or unresolved context.
- (0.8.1) Floating VIPs (`deprecated` or `/32`) are ignored when probing a VM's private IP; k3s installed inside a running Colima guest is detected.
- (0.8.3) Settings screen (sidebar, `⌘,`) to choose the browser and terminal ClusterDeck opens, with fallback to the system default (see [ADR-0015](adr/0015-browser-and-terminal-settings.md)). A Colima/Lima profile's stored SSH endpoint and generated SSH config follow the VM's current port after a restart, and actions on a stopped VM fail fast.
- (0.9.0) Delete Colima/Lima runtimes, single inventory machines (Colima, Vagrant) and whole environment groups behind a two-step typed confirmation and a lifecycle lock (see [ADR-0012](adr/0012-local-runtime-delete.md)).
- (0.9.1–0.9.2) Test connection updates only the SSH step and keeps the last persisted Kubeconfig/Verify state; Detect local VMs refuses to fill a Vagrant host with a volatile `127.0.0.1:<port>` forward.
- (0.10.0) The Tauri/React shell was replaced by the native SwiftUI app (workflow and on-disk formats unchanged, [ADR-0016](adr/0016-rust-core-swiftui-native-shell.md)). Requires macOS 14 or later; releases are ad-hoc signed `.app`/`.dmg` built by `scripts/build-app.sh`; adds a menu-bar extra with per-cluster quick actions and a new app icon.

## In progress

- Infrastructure VM inventory (status: in progress) — implemented: observation across Colima, VirtualBox, VMware Fusion (running VMs only), and Vagrant; disk, guest IP, and creation-time metadata where the provider exposes them; evidence-based Kubernetes detection; `stale` marking for vanished Vagrant projects; identity-based reconciliation, resource totals, and one-click profile creation from observed environments. Not implemented: stopped standalone Fusion VMs, per-field source/freshness recording, versioned credential-free manifest import (see [ROADMAP-infrastructure.md](ROADMAP-infrastructure.md)) (merging InfraDeck into ClusterDeck per [ADR-0008](adr/0008-vm-inventory-environment-source.md) and `.omc/plans/infradeck-merge.md`).

## Partial / environment-dependent

- Unit/FakeRunner tests prove application control flow but cannot prove real OpenSSH, kubectl, native filesystem, or target-cluster behavior; critical-path changes require real-binary/runtime evidence where practical.
- Password-mode SSH authentication (#26) is covered by unit tests that assert on real argv/env construction (no `BatchMode=yes`, has `StrictHostKeyChecking=accept-new`, uses `sshpass -e` with `SSHPASS`), but has not been exercised against a real password-authenticating SSH target: no such target was available in the development environment (the local Colima VM used for other real-process checks only supports key-based auth).
- The application remains macOS-first; other platform support should not be inferred from a portable Rust core alone.

## Not claimed

- ClusterDeck is not a general Kubernetes administration console.
- No autonomous agent-driven local/remote mutation surface is enabled by the OpenForge security profile documentation.

## Evidence

- `README.md`
- `AGENTS.md`
- `docs/ARCHITECTURE.md`
- `docs/03-mvp-design.md`
- `crates/` and `macos/ClusterDeckApp/`
- repository `make verify` / CI
- PR #16 (`e7daf5bcf64786c3d253674f6f0486882d040d70`)
- commit `d4d143a` (local runtime provider, kubeconfig endpoint fetch, status banner UI)
- `docs/adr/0005-local-host-detection-prefills-profiles.md`
- `docs/adr/0006-private-ca-local-trust.md`
- commit `cee7aea` (private CA local trust merge) and commit `066f720` (CA remove/manage fast-follow)
- commit `a0045c0` (CA/leaf certificate health warnings) and commit `c3eb682` (false-positive expiry fix, issue #25)
- commit `73e2312` (kubeconfig fetch over SSH exec instead of scp, issue #23)
- commit `21458de` (TLS certificate verification on the curl Kubernetes API fallback path, issue #24)
- commit `5e617d3` (local runtime discovery dashboard, issue #14 Phase 1) and commit `e6ff486` (relocated to Settings at the time; now on the Infrastructure screen)
- commit `268feab` (`clusterdeck-connection-workflow` skill re-verified, issue #22); evidence at `research/issue-22-connection-workflow-replay-2026-09-22.md`
- commit `cb85aff` and commit `24b231c` (release workflow: macOS `.dmg` draft GitHub Release on `v*` tag push, third-party Actions pinned to commit SHAs)
- branch `feat/26-password-ssh-auth` (password-based SSH authentication mode, issue #26)
- `docs/adr/0008-vm-inventory-environment-source.md` (VM inventory environment source and profile creation)
- `docs/ROADMAP-infrastructure.md` (infrastructure roadmap preserved from InfraDeck)
- `.omc/plans/infradeck-merge.md` (InfraDeck absorption plan and architectural amendments)
- `docs/adr/0011-built-in-local-dns.md` (built-in local DNS with per-zone `/etc/resolver` entries)
- `docs/LOCAL-DNS.md` (built-in local DNS user guide and troubleshooting)
- `CHANGELOG.md` (0.7.0 through 0.10.0) and release tags
- `docs/adr/0012-local-runtime-delete.md`, `docs/adr/0013-update-check.md`, `docs/adr/0014-service-login-credentials.md`, `docs/adr/0015-browser-and-terminal-settings.md`
