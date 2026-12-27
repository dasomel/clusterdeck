# Changelog

All notable changes to ClusterDeck will be documented here.

The format follows the principles of Keep a Changelog and uses semantic versioning where releases are applicable.

## [Unreleased]

## [1.0.1] - 2026-12-27

First stable release. It contains everything in 1.0.0-rc.1 (below) plus the changes listed here; there is no separate 1.0.0 build. Requires macOS 14 or later.

### Changed

- When SSH times out with no output and the profile's key lives in `~/Documents`, `~/Desktop` or `~/Downloads`, Connect now says macOS may be waiting for the Files & Folders permission, instead of only suggesting the VM is hung.
- `scripts/build-app.sh` signs with `CLUSTERDECK_SIGN_IDENTITY` when set, so local rebuilds keep macOS privacy grants; releases remain ad-hoc signed.
- Dependencies: tokio 1.54.2, chrono 0.4.46, serde_json 1.0.157, sha2 0.11.3 (patch updates, supersedes #195, #196, #197, #202).

## [1.0.0-rc.1] - 2026-12-25

Release candidate for 1.0.0. Requires macOS 14 or later.

### Added

- Connect from the menu bar or Overview in one click, with the result and retry shown in place; profiles that need a password or bootstrap open the main window
- Live Connect progress with an Activity log, and a read-only Connection Doctor that checks VM, SSH, kubeconfig, API and DNS and offers one-click fixes
- A dismissible notice when Connect finds and repairs a recreated VM or cluster
- `⌘K` command palette, and a menu bar view with cluster health, quick actions and "Connect all failing"
- Start a stopped Vagrant VM from a profile bound to its project (runs `vagrant up` after confirmation; can take several minutes)
- Vagrant profiles re-resolve their SSH endpoint on Connect, and Lima VMs are checked for Kubernetes during detection

### Changed

- Colors adjusted to meet WCAG AA contrast (light-mode accent and warning are visibly different), with hover states, focus rings, glyphs alongside status colors, VoiceOver labels and Reduce Motion support
- `⌘R` refreshes only the visible section; `⌘N` creates a cluster from the File menu on Clusters
- Downgrade note: builds without Vagrant support hide `provider: vagrant` profiles; the data is kept in `profiles.yaml` ([COMPATIBILITY §2.3](docs/COMPATIBILITY.md#23-vagrant-sourced-profiles))

### Fixed

- Connect fails fast on stopped or unresponsive VMs and stale endpoints instead of hanging (about 30 seconds against a stopped VM, down from about 100); CA discovery is skipped when there is nothing to map
- The local DNS responder is recovered at startup before resolver files are cleaned up
- Detection is time-bounded, and the control plane is chosen by where a kubeconfig is actually found
- Re-detecting a stopped Vagrant VM in the editor keeps the saved address and key instead of clearing them
- Reading a Vagrantfile in a protected folder no longer freezes the app while macOS asks for folder access
- README screenshots are rendered from demo data (`scripts/gen-screenshots.sh`)

## [0.10.0] - 2026-12-22

### Changed

- **Requires macOS 14 or later.** The SwiftUI app sets `LSMinimumSystemVersion` to 14.0; earlier
  releases did not declare this requirement.
- Replaced the Tauri 2 + React shell with a native **SwiftUI** app on a pure-Rust core
  (`crates/clusterdeck-core`), bridged by UniFFI (`crates/clusterdeck-ffi`). The Discovery →
  Bootstrap → SSH → kubeconfig → Verify workflow, all privileged operations and the profile/state
  formats on disk are unchanged (ADR-0016, supersedes ADR-0001's shell choice).
- Release artifacts are now built with `scripts/build-app.sh` (ad-hoc signed `.app` / `.dmg`);
  the app no longer embeds a WebView or Node toolchain.
- Single workspace version in the root `Cargo.toml`.
- Documentation refreshed for 0.9.2 behaviour (release status, Trusted CAs / Local Runtime locations, the `profiles.yaml.pre-local-dns.bak` backup name, implementation status)

### Added

- New app icon (glass card deck + cluster graph), rendered reproducibly by `scripts/gen-app-icon.sh`.
- Menu-bar extra with per-cluster quick actions.

### Fixed

- The profile editor's "Detect local VM" tooltip now names Vagrant alongside Colima and Lima, matching what detection finds (also in the SwiftUI shell)

## [0.9.2] - 2026-11-25

### Fixed

- Add cluster → Detect local VMs no longer fills a Vagrant host with a volatile `127.0.0.1:<forwarded port>` when the VM's private IP cannot be determined. It shows an actionable message instead (start the VM / add a private_network, use Infrastructure → Set up cluster, or type the IP), matching the Infrastructure path that already refused loopback-only results (#164)

## [0.9.1] - 2026-11-25

### Fixed

- Test connection no longer flips a verified cluster's rail to Kubeconfig "not synced" / Verify "failed": a probe-only test updates the SSH step only, and Kubeconfig/Verify keep the last persisted verification (#160)

## [0.9.0] - 2026-11-23

### Added

- Delete a single machine from its row in the Infrastructure inventory table (Colima profiles and Vagrant machines, running or stopped), with the same two-step typed confirmation and lifecycle lock as the local runtime and environment-group delete. The dialog lists the exact targets; if the state changes before you confirm, nothing is deleted. Vagrant machines are destroyed by project directory, not by id, and only when the machine's local `.vagrant` identity matches the confirmed plan and its name is not a prefix of another Vagrant machine id; the destroy runs with a fully pinned Vagrant environment, and a group delete re-checks each machine right before destroying it and stops at the first mismatch. Removing a stale Vagrant entry runs `vagrant global-status --prune`, which removes every stale cache entry, and the dialog lists them all (ADR-0012)
- Delete local runtime instances (Colima/Lima/Vagrant) and whole environment groups from the Infrastructure screen (ADR-0012)

## [0.8.3] - 2026-11-22

### Added

- Settings screen (sidebar, `⌘,`) to choose which installed browser opens endpoint URLs and which terminal opens SSH sessions and VM shells (ADR-0015); defaults and an uninstalled choice fall back to the system browser / default SSH handler / Terminal with a notice

### Fixed

- Keep a Colima/Lima profile's SSH endpoint current after a VM restart: when the re-resolved port/address differs, the stored host and the generated `~/.clusterdeck/ssh/<profile>.conf` are both updated (so `ssh <alias>` / Open SSH session no longer hit the old port), the re-resolve is bounded to 30 s, and Connect/Test/Open SSH session now fail fast with "VM '<name>' is Stopped — start it first" when the Colima/Lima VM is not running, instead of connecting to its stale port (#165)

## [0.8.2] - 2026-11-18

### Added

- Reveal login for SSO-protected apps: the Keycloak endpoint now lists its permanent admin (`keycloak-admin` / `keycloak-admin-credential`, never the bootstrap admin) and the realm users (`keycloak-user-passwords`), and endpoints that sign in via Keycloak (APISIX `openid-connect` route or a literal issuer env on the backend pod) show the same realm users next to their own admin login, with per-source error codes so one forbidden Secret does not hide the rest
- SSO evidence now also comes from OAuth/OIDC env names on the backend pod and from a read-only HTTP probe of the app's login surface (NextAuth `/api/auth/providers`, or a redirect to a Keycloak realm), only when the cluster has exactly one Keycloak; a missing app admin Secret no longer hides the SSO accounts
- Profile setting "SSO username template" (default `{key}`, e.g. `beluga-{key}`) so Keycloak realm users whose login name differs from the `keycloak-user-passwords` key (LDAP-federated realms) show the right username

## [0.8.1] - 2026-11-16

### Changed

- Reveal login no longer offers Keycloak: its bootstrap admin is temporary and usually deleted, so the revealed login returned 401 (#167)

### Fixed

- Reveal login now resolves the admin Secret from the backend workload's env `secretKeyRef` (Grafana `admin.existingSecret`, Gitea admin username from `GITEA_ADMIN_USERNAME`), falling back to the static convention, so revealed Grafana and Gitea credentials actually log in (#167, ADR-0014 D2 amendment)
- Ignore floating VIPs (`deprecated` or `/32` addresses) when probing a VM's private-network IP, so a kube-vip/keepalived address on the VMware host-only NIC can never be stored instead of the node's own host-only IP, while the VMware NAT DHCP address stays a last-resort fallback (#164)
- Detect k3s installed inside a running Colima guest (Colima's own Kubernetes disabled, runtime `containerd`/`docker`): Discovery now probes the guest for `/etc/rancher/k3s/k3s.yaml` over the Colima SSH endpoint so the profile gets a kubeconfig source (#168)

## [0.8.0] - 2026-11-16

### Added

- Reveal initial-admin login credentials on demand for discovered cluster endpoints backed by known services (`argocd-server`, `<release>-grafana` / `grafana`, `keycloak`, `harbor-core` / `harbor`, `gitea-http`, `superset`), gated by the user's own Kubernetes RBAC (`kubectl auth can-i`) with kubeconfig impersonation refused. Values are masked until Reveal, never persisted or logged, and cleared from the panel and (if unchanged) the clipboard after 60 s. APISIX routes that forward to a Service in another namespace are supported and flagged with a cross-namespace warning (#161, #162, [ADR-0014](docs/adr/0014-service-login-credentials.md))

### Fixed

- Reach LAN API servers from the app when macOS Local Network Privacy blocks Homebrew `kubectl`: service-login and APISIX upstream lookups retry once through `/usr/bin/curl` with the same pinned credential. The shared curl path is hardened for every caller: `-q` ignores `~/.curlrc`, the bearer token moves from argv to an owner-only header file, an unusable CA or unresolvable context fails closed, `tokenFile` wins over an inline token, and authoritative 401/403/404 answers are not retried (#161, #162)
- Show status messages (scan results, warnings, errors) on the Clusters screen; previously they were only visible on Overview (#157, #159)
- Name generated profiles consistently as `<name> (<Provider>)`, e.g. `beluga (Colima)` instead of `Colima beluga`; profile ids and existing saved names are unchanged (#158)

## [0.7.1] - 2026-11-16

### Fixed

- Refresh the local DNS responder after an app update again: the responder self-test compared the runner's trimmed output with the token plus a newline, so the real app always failed it ("self-test failed (unexpected stdout token)"). Since 0.6.1 this left `~/.clusterdeck/bin/clusterdeck-dns` at the old build after an update, skipped the startup check from #150, and refused any apply that had to reinstall the binary, including a first-time local DNS setup (#154, #155)

## [0.7.0] - 2026-11-15

### Added

- Check for newer stable releases at launch and from **ClusterDeck → Check for Updates…** in the macOS menu bar; open available releases in the browser for manual installation. The launch check is one unauthenticated GET to the GitHub Releases API with no user or infrastructure identifiers (#145, #146, [ADR-0013](docs/adr/0013-update-check.md))
- Collapse and expand every panel card (cluster facts, hosts, name resolution, node aliases, discovered endpoints, CAs, kubeconfig source, local runtimes); header actions such as Scan and Sync stay visible while collapsed, and the open/closed state is remembered per card (#152)
- Guided real-Mac verification script for the local DNS lifecycle, `scripts/verify-local-dns-lifecycle.sh` (#95, #149)

### Fixed

- Keep local DNS working after a reboot or login: the app could start before the DNS LaunchAgent bound its port, so the startup check removed every ClusterDeck `/etc/resolver` file (behind an admin prompt) and nothing restored them once the agent came up. Startup now waits up to 30 s for the agent before treating it as dead, without blocking a user Sync; a genuine port squatter is still cleaned up (#150, #151)

### Changed

- Documentation refreshed for 0.6.x behaviour (#147, #148)

## [0.6.1] - 2026-11-05

### Fixed

- Never install a non-app binary as the local DNS responder: a sync run from another process (e.g. a test harness) could copy that executable over `~/.clusterdeck/bin/clusterdeck-dns`, crash-looping the LaunchAgent and removing every ClusterDeck `/etc/resolver` file. The candidate now must pass a side-effect-free `--dns-responder-selftest` before it replaces the installed responder; otherwise the old binary, zones and resolver files are left untouched (#139, #140)
- Stop warning "no server auth usage" for leaf certificates without an Extended Key Usage extension (cert-manager's default when `usages` is unset): an absent EKU is unrestricted and macOS accepts it for TLS. The warning now appears only when an EKU is present without serverAuth or anyExtendedKeyUsage (#137, #138)

### Known limitations

- Same as 0.6.0: unverified local DNS lifecycle paths (#95), ad-hoc signing, and the Intel (`x64`) build is not tested on Intel hardware

## [0.6.0] - 2026-11-04

### Changed — BREAKING

- Move node aliases and per-profile local DNS zones from `*.clusterdeck.local` to `*.clusterdeck.internal`: macOS stalls about 5 s on every negative lookup under mDNS `.local` (measured 5003-5043 ms vs 1-2 ms under `.internal`; adding an SOA to the NXDOMAIN had no effect). Node aliases in the hosts block and the alias zone are renamed with no dual emission; ClusterDeck removes its own old `/etc/resolver/*.clusterdeck.local` files and legacy hosts lines on the next apply (one admin prompt), even in protection mode, `clusterdeck.local` stays reserved, and external uses of the old names must be updated (#119, #123, [ADR-0011](docs/adr/0011-built-in-local-dns.md) D6 amendment)

### Added

- Show each VM's address in the Local Runtime panel (#14, #122)

### Fixed

- Reconnect to recreated VMs whose host keys changed: concurrent host probes ran `ssh-keygen -R` in parallel on the same `known_hosts`, and its temp-file + rename rewrite lost the other runs' removals, so stale keys survived the retry ("Host key verification failed"). Pruning is now serialized, and for non-22 ports only the `[addr]:port` entry is pruned instead of also deleting the unrelated `addr:22` key (#128, #132)
- Detect running VMware Vagrant machines again: vagrant-vmware-desktop 3.x writes the absolute `.vmx` path into the machine `id` file, which failed path validation, so every VM was reported "stale" and Infrastructure could not set up or refresh the cluster. An absolute id is accepted only when it resolves to a file inside that machine's own `.vagrant` directory (#130, #133)
- Use the VM's private network IP for VMware Vagrant hosts: `vagrant ssh-config` reports either a forwarded `127.0.0.1:<port>` endpoint or the DHCP NAT address, so hosts were saved with addresses whose node DNS aliases resolved to the Mac itself. VMware machines (and loopback endpoints) now prefer the static IP, then the private IP probed over SSH (retrying once after pruning a changed host key), then the ssh-config address; other providers keep the previous order (#129, #134)
- Refresh profiles created by the earlier detection flow from Infrastructure: their `vagrant-<project>` id differed from the inventory's `vagrant-<project>-<hash>`, so refresh was refused as an address conflict with the profile itself. Such a profile is now updated in place, keeping its id and settings, only when its host names match exactly and every host key lives in that project's `.vagrant/machines/<host>/` ([ADR-0008](docs/adr/0008-vm-inventory-environment-source.md) amendment, #131, #135)

### Known limitations

- Some local DNS lifecycle paths are covered by unit tests but not yet verified on a real Mac: the agent surviving logout/login, port-squatter cleanup (D-DEAD), cancelling the administrator prompt, and removing the last local DNS profile (#95)
- Builds remain ad-hoc signed (no Apple Developer ID): macOS shows an "unidentified developer" warning, and file-access permissions such as Documents may need re-granting after each update
- The Intel (`x64`) build is cross-compiled and not tested on Intel hardware

## [0.5.0] - 2026-10-27

- Add built-in local DNS to resolve cluster hostnames in Safari and URLSession without editing `/etc/hosts`: previously, macOS WebKit, Safari, and `URLSession` ignored `/etc/hosts` mappings on certain macOS configurations, leaving ingress hostnames unreachable in the browser. Profiles can now opt in via `host_mapping: local_dns` (replacing `manage_hosts_file: bool` with automatic migration and a `profiles.yaml.pre-local-dns.bak` backup). An authoritative, non-recursive loopback DNS responder (`127.0.0.1:15353`) managed by a user LaunchAgent (`com.clusterdeck.dns`) serves records from `~/.clusterdeck/dns/zones.json` for approved private zones (requiring at least three labels and a private TLD) and node aliases (`<dns-label>.clusterdeck.local`) via macOS `/etc/resolver/<zone>` files ([ADR-0011](docs/adr/0011-built-in-local-dns.md), [docs/LOCAL-DNS.md](docs/LOCAL-DNS.md), #87, #89, #90, #92, #96)
- Enforce marker ownership, make-before-break updates, an ownership gate, and root privilege separation for local DNS and hosts management: resolver files are strictly marker-owned (`# managed by ClusterDeck (profile: <id>)`) so unmanaged or foreign files are never modified, and cross-profile zone takeovers require explicit approval; changes run in a single privileged script with make-before-break ordering (resolver writes and additive hosts changes before any removal) so a failure at any step still leaves a working mapping, and each resolver file is written atomically as root (`mktemp` inside `/etc/resolver` → `chmod 0644` → symlink/owner check → `mv -f`); resolver files are only written or retained while an ownership gate verifies that the LaunchAgent PID matches `lsof` loopback listeners, preventing 30-second `getaddrinfo` lookup stalls when the responder is inactive; and the root-run `/etc/hosts` and `/etc/resolver` write scripts no longer copy user-writable staged files directly, verifying sha256 checksums in root-owned temporary files in `/private/etc` and validating that staged paths are shell-quoted to close confused-deputy risks (#88, #91)
- Refresh local DNS on Connect, warn on failed endpoint discovery, and streamline zone approval: Connect now automatically triggers a non-fatal DNS zone refresh for `LocalDns` profiles under a lane lock, prompting for administrator privileges only when the active zone set changes; endpoint discovery failures now preserve existing cached records and display an actionable warning banner (such as prompting to connect first when the Kubernetes API is unreachable) instead of failing silently; and the Endpoints tab introduces a single "Approve <zone>" action per suggested zone (via `suggest_dns_zones`) without requiring a prior sync, while clarifying whether hostnames and bastion aliases are actively served by local DNS (#92, #94)
- Reach bastion-only cluster APIs through an app-managed SSH tunnel: previously, clusters with private control planes behind a bastion could not be verified or targeted by `kubectl` because the fetched kubeconfig pointed to an unreachable private IP address. Connect now establishes an on-demand background SSH tunnel (`ssh -N -L 127.0.0.1:<port>:<host>:<port>` using the generated profile SSH config) and rewrites the stored kubeconfig server URL to loopback while preserving `tls-server-name` for TLS verification. Tunnelling requires pinned inline CA certificates to protect loopback traffic from rogue root certificates, allocates deterministic local ports per profile (`16443 + FNV-1a(id) % 1000`) with fallback, and stops tunnels on profile deletion or app exit ([ADR-0009](docs/adr/0009-bastion-api-tunnel.md), #76, #75)
- Carry the bastion private key identity through SSH probe and key-deployment hops: previously, `build_ssh_target_args` and `ssh-copy-id` used `-J` / `ProxyJump` without specifying the bastion's private key, causing connection probes through a bastion to fail with "Permission denied (publickey)" when the key was not loaded in `ssh-agent`. The bastion hop is now constructed as a quoted, %-escaped `ProxyCommand` carrying `-i '<bastion key>'` and `IdentitiesOnly=yes` alongside `BatchMode=yes` and `StrictHostKeyChecking=accept-new` (#74, #73)
- Warn when profiles map duplicate hostnames in `/etc/hosts` and offer one-click conflict resolution: previously, when two profiles mapped identical ingress hostnames, macOS resolved to whichever block appeared first, silently routing browser traffic to the wrong cluster and triggering certificate errors while forcing users to manually switch profiles to clear the stale block. The Endpoints tab now analyzes `/etc/hosts` line positions to report winning and losing hostname conflicts, and opens a confirmation modal after Sync (or via "Resolve…") that clears shadowed profile blocks directly using `remove_hosts_file_cmd` (#79, #83, #77, #82)
- Flush the macOS DNS cache immediately after updating `/etc/hosts`: previously, `dscacheutil` and `mDNSResponder` cached previous hostname lookups after `/etc/hosts` was rewritten or cleared, causing browsers and CLI tools to connect to stale IP addresses until the cache expired. Privileged hosts file updates now chain `/usr/bin/dscacheutil -flushcache` and `/usr/bin/killall -HUP mDNSResponder || true` within the same privileged AppleScript execution step without prompting for administrator credentials a second time (#85, #84)
- Drop stray `$` from the bastion alias in the Endpoints tab: previously, the bastion hostname in the Endpoints tab rendered as `bastion.$<profile>.clusterdeck.local` due to unescaped `${profile.id}` JSX text; corrected the label to display `bastion.<profile>.clusterdeck.local` (#81, #80)
- Add optional per-profile `gateway_address` (IP only): when set, every discovered Ingress/APISIX/Istio/Gateway/Service endpoint, and so the `/etc/hosts` block, maps to it instead of the cluster LB IP or the control-plane private address. Fixes endpoints of private-node cloud clusters behind an external load balancer. Existing profiles are unchanged ([ADR-0010](docs/adr/0010-profile-gateway-address.md))
- Absorb InfraDeck into ClusterDeck: observe local VM inventory across Colima, VirtualBox, VMware Fusion, and Vagrant with exact-identity reconciliation (`runtime:runtime_id`), resource capacity totals (CPU, RAM, disk in GiB), and evidence-based Kubernetes detection ([ADR-0008](docs/adr/0008-vm-inventory-environment-source.md))
- Add one-click "Set up cluster" action from observed multi-node environments, auto-saving a new profile via `store::upsert_profile` (superseding ADR-0005 D1 for this flow) and safely refreshing host address/port without overwriting custom profile settings
- Enforce bounded provider process execution via `CommandRunner::run_bounded` (10s timeout, 2 MiB stream caps, `LC_ALL=C`, stdin null, `kill_on_drop(true)`) and strict path-segment validation before any local file read
- Support built-in synthetic Demo mode (3-node Vagrant/VMware cluster) without running host commands; retire external InfraDeck repository and omit the standalone CLI binary to keep the Rust library API clean
- Keep local DNS records when endpoint discovery succeeds only partially (classified per kind, so a Services 403 no longer wipes ingress records); serialize save+apply and Sync; persist scans and unattributed records; stop re-prompting for a zone the user cancelled on Connect; warn on a partial Scan (#99, #101, #102, #103)
- Scope `/etc/resolver` changes to the profile being saved, synced or deleted, so another profile's pending or cancelled zone changes are never written along with it (#100, #104)
- Preserve invalid profiles and unknown fields in `profiles.yaml` across saves, deletes and ownership switches instead of silently dropping them (#59, #105)
- Reap orphaned SSH API tunnels on startup with a PID-recycling guard, then restore the API tunnels of previously connected bastion profiles in the background; stop tunnels through owned process handles, keep the port slot until cleanup finishes, keep `current-context` on background kubeconfig merges, serialize kubeconfig writes, and reconcile the `~/.kube/config` server port after a restore (#97, #106, #111, #112, #116, #118)
- Generate an explicit `ProxyCommand` instead of `ProxyJump` in profile SSH configs: Terminal's SSH button runs ssh with argv[0] `-ssh`, which OpenSSH 10.3 copies into the implicit ProxyJump command and breaks every bastion host (#110)
- Add real-Mac local DNS verification scripts that exit non-zero on any mismatch, stall or lookup error (`scripts/test-real-mac-local-dns.sh`, `scripts/verify-safari-resolution.swift`, #95, #117)
- Document compatibility guarantees, the downgrade policy and code signing (#97, #107); bump the Tauri 2.12 stack (#108)
- Build release artifacts for both Apple Silicon (`aarch64`) and Intel (`x86_64`) Macs

### Known limitations

- Negative lookups in `<profile>.clusterdeck.local` zones take about 5 s: macOS waits for multicast DNS after the responder's NXDOMAIN. Existing names resolve immediately, and zones outside `.local` are unaffected (#119)
- Some local DNS lifecycle paths are covered by unit tests but not yet verified on a real Mac: the agent surviving logout/login, port-squatter cleanup (D-DEAD), cancelling the administrator prompt, and removing the last local DNS profile (#95)
- The Endpoints tab does not refresh the responder generation label after Connect
- The Intel build is compiled on an Apple Silicon CI runner and has not been launched on Intel hardware
- Builds are ad-hoc signed and not notarized, so macOS shows an "unidentified developer" warning on first launch

## [0.4.1] - 2026-09-29

- Skip remote kubeconfig candidates that have no authentication settings or broken context references, then continue probing later paths. Report the rejected candidate and remote read-permission guidance if no usable file is found.
- Do not verify a stale or generated credential-free profile kubeconfig after Connect / Sync fails to fetch a fresh one, or merge that placeholder into `~/.kube/config`; show the fetch failure instead of a misleading Kubernetes `EOF`.
- Include both `kubectl` and `curl` errors when Kubernetes verification fails.

## [0.4.0] - 2026-09-29

- Re-resolve the SSH address, port, and identity of profiles created from a detected Colima/Lima instance before every SSH-using action (Test Connection, Connect/Sync, Bootstrap, kubeconfig fetch, Verify, endpoint discovery, SSH session); Colima/Lima forward a new SSH port on each VM restart, which previously left the saved port stale and failed with "Connection refused". Profiles record their origin in a new optional `local_runtime` field; existing profiles load unchanged (#14)
- Fix Colima detection when ClusterDeck is launched from Finder/Dock: child processes now receive the resolved tool search path, so `colima` can find its own `limactl`
- Match the Save and Cancel button size in modal footers

## [0.3.0] - 2026-09-24

- Add local runtime lifecycle actions for Colima/Lima instances: Start/Stop/Restart, open a VM shell, open a host-side shell scoped to the instance's Docker/kube context (no global `docker context use`/`kubectl config use-context` mutation), and copy a plain-text runtime summary; guarded by strict instance-name validation, a fresh-discovery re-check before every action, and a per-instance concurrency lock (#14 Phase 2, ADR-0007)
- Show the app version in the sidebar header (#33)
- Fix remote kubeconfig fetch for non-root SSH users: a remote `cat: ... Permission denied` no longer aborts the candidate-path loop as if it were an SSH auth failure, `~/.kube/config` now expands via `$HOME`, and `sudo -n` never waits on a password prompt (#31)
- Validate `KubeconfigSource.remote_path` against shell-quoting breakouts on save and at the fetch sink, without dropping legacy profiles on load (#39)
- Set `tls-server-name` to the original kubeconfig server host instead of the profile label, and align the curl verification fallback via `--connect-to` (#39)
- Add rke2 and k0s kubeconfig candidate paths; resolve CLI tools from absolute `$PATH` entries after the fixed directories (#39)
- Bump tauri 2.11.6, base64 0.23, sha1 0.11, sha2 0.11 (#38)

## [0.2.0] - 2026-09-23

- Add password-based SSH authentication as a per-host auth mode (`key` default | `password`): `sshpass -e` + `SSHPASS` env only, never argv/config/logs/YAML; consistent across Connect, Test Connection, and kubeconfig fetch; bounded by a 30s timeout; password auth through a bastion is refused explicitly (#26)
- Fix kubeconfig merge to upsert existing cluster/context/user entries by name instead of relying on `kubectl config view --flatten`, which kept the first (stale) occurrence on a name collision (#27)

## [0.1.0] - 2026-09-22

- Initial OSS repository bootstrap
- Define macOS-first Tauri/Rust/React architecture
- Add multi-VM SSH bootstrap design
- Add remote kubeconfig management design
- Add Bastion/ProxyJump design
- Add Kubernetes connectivity verification design
- Add on-demand local VM detection (Colima/Lima/Vagrant) that prefills the Profile editor (ADR-0005)
- Add Kubernetes API endpoint discovery (APISIX/Ingress/Istio/Gateway API/Service) for kubeconfig endpoint normalization
- Add `StatusBanner`, `KubeconfigManager`, and `ConfirmModal` UI components
- Add private cluster CA discovery and local trust via the macOS login keychain, with CA-rotation detection (ADR-0006)
- Add CA trust removal from the endpoints view and a cross-profile Trusted CAs list in Settings
- Add CA/leaf certificate health warnings (missing `serverAuth` EKU, expiry, SAN coverage, CA structural validity) surfaced per discovered CA
- Fix kubeconfig fetch to read over SSH exec instead of shelling out to `scp`, closing a temp-file permission window (#23)
- Finish local runtime discovery dashboard: architecture/CPU/memory/disk display and Docker context association for Colima/Lima instances, surfaced in Settings (#14 Phase 1)
- Re-verify the `clusterdeck-connection-workflow` Agent Skill via real-target fresh-session replay (#22)
- Fix a false-positive CA/leaf certificate expiry warning when `openssl` fails for a reason unrelated to genuine expiry (#25)
- Fix TLS certificate verification being disabled on the curl Kubernetes API fallback path (#24)
- Add a GitHub Actions release workflow that builds a macOS `.dmg` and creates a draft GitHub Release on `v*` tag push
