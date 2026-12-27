# ClusterDeck

> A lightweight macOS-first desktop app for discovering, bootstrapping, and connecting to VM and Kubernetes environments.

**English** | [한국어](README-ko.md)

ClusterDeck is designed for environments that are frequently created, deleted, or re-addressed. It keeps a human-friendly Profile name stable while automating SSH access, optional SSH key bootstrap, Bastion/ProxyJump access, remote kubeconfig retrieval, and Kubernetes connectivity verification.

## Current Status

ClusterDeck is a **pre-1.0, source-first project**. The repository currently documents and implements the workstation-access flow around Profiles, SSH, bastion/ProxyJump, kubeconfig retrieval/normalization, and Kubernetes connectivity checks.

Releases up to 0.10.0 (2026-12-22) are available as macOS `.dmg` artifacts; the release pipeline builds ad-hoc signed apps, so macOS blocks the first launch; follow [First Launch (Gatekeeper)](docs/COMPATIBILITY.md#32-first-launch-gatekeeper). ClusterDeck is scoped to workstation access, VM inventory, and local runtime workflows; broad fleet management and a general Kubernetes administration console are outside its scope.

## What ClusterDeck Changes on Your Mac

ClusterDeck asks macOS for permission before touching anything outside its own data directory (`~/.clusterdeck/`). It never overwrites a file it doesn't own — it only ever writes inside a clearly marked block and leaves everything else in that file untouched. Specifically:

- **Login Keychain (CA certificates)** — when you choose to trust a cluster's internal CA (an opt-in action per discovered endpoint, or from Kubeconfig → Trusted CAs), ClusterDeck adds that certificate to your **login keychain** (never the System keychain), scoped only to the SSL/TLS trust policy. macOS will show its own authorization prompt (password or Touch ID) each time. You can inspect what's trusted in Keychain Access.app at any time, or remove it from ClusterDeck itself (Kubeconfig → Trusted CAs, or the "Remove" action on a trusted endpoint) — both properly untrust the certificate rather than just forgetting it locally.
- **`/etc/hosts`** — off by default, opt-in per Profile. When enabled, ClusterDeck writes cluster-internal domain entries inside a single marked block (`# >>> ClusterDeck BEGIN (profile: <id>) >>>` … `# <<< ClusterDeck END (profile: <id>) <<<`) via a macOS admin-privileged prompt. It only ever edits its own block for that profile.
  - Optional **Gateway address** (IP): for clusters whose gateway sits behind an external load balancer (private nodes), discovered endpoints map to this IP instead of the cluster's private address. For a local runtime whose ingress VIP is not routable from the Mac, `gateway_address: 127.0.0.1` can target a host-side listener.
- **Local DNS (`/etc/resolver/<zone>`)** — opt-in per Profile (`host_mapping: local_dns`). Recommended over `/etc/hosts` for full macOS Safari/Network.framework compatibility and zero-prompt record updates. Writes dedicated `/etc/resolver/<zone>` files pointing to a loopback-only authoritative responder (`127.0.0.1:15353`) run via a user LaunchAgent. See [Local DNS User Guide](docs/LOCAL-DNS.md).
- **`~/.ssh/config`** — ClusterDeck adds one `Include ~/.clusterdeck/ssh/*.conf` line and keeps its own per-profile SSH options in that included directory, rather than writing directly into your config.

If you ever want to remove everything ClusterDeck has added: untrust its CAs from Keychain Access.app (or ClusterDeck's own Kubeconfig → Trusted CAs tab), delete the marked block(s) from `/etc/hosts` if you opted in, remove any marked files from `/etc/resolver/`, remove the `Include` line from `~/.ssh/config`, and delete `~/.clusterdeck/`.

On launch, ClusterDeck checks for updates with one unauthenticated GET to `api.github.com`, sending only the app name and version (no user or infrastructure identifiers). Use **ClusterDeck → Check for Updates…** in the macOS menu bar to check manually or open an available release in your browser. Downloads and installation remain manual; launch failures are silent. See [ADR-0013](docs/adr/0013-update-check.md).

The Local Runtime panel shows each VM address when one is available.

## Core Flow

```text
IP / Host Discovery
        ↓
SSH Connectivity
        ↓
SSH Bootstrap (optional)
        ↓
SSH Alias / ProxyJump
        ↓
Remote kubeconfig Fetch
        ↓
kubeconfig Normalization
        ↓
Local Profile
        ↓
Kubernetes Connectivity Check
```

## Screenshots

Rendered from fictional demo data by `scripts/gen-screenshots.sh`; the images follow your light or dark theme.

**Cluster dashboard** — the connection rail after a successful Connect, with node host aliases and discovered Ingress, APISIX and Gateway endpoints:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-dark.png">
  <img src="docs/screenshots/dashboard-light.png" alt="Cluster dashboard with a connected rail, node host aliases and three discovered endpoints">
</picture>

**Connection Doctor** — one card per hop; here the Kubernetes API hop fails and offers fixes:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/connection-doctor-dark.png">
  <img src="docs/screenshots/connection-doctor-light.png" alt="Connection Doctor with a failing Kubernetes API hop and two suggested fixes" width="560">
</picture>

**Command palette (⌘K)** — search clusters and run actions from the keyboard:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/command-palette-dark.png">
  <img src="docs/screenshots/command-palette-light.png" alt="Command palette open over the cluster dashboard">
</picture>

**Overview** — the cluster fleet, local VM resources and what needs attention:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/overview-dark.png">
  <img src="docs/screenshots/overview-light.png" alt="Overview screen listing three clusters, infrastructure usage and one item needing attention">
</picture>

## Initial Scope

- macOS-first desktop application
- Rust core (`crates/clusterdeck-core`) + SwiftUI native shell (`macos/ClusterDeckApp`), bridged by UniFFI (`crates/clusterdeck-ffi`) — see ADR-0016
- Multi-VM host Profiles
- SSH key bootstrap and alias management
- Bastion / ProxyJump support
- Remote kubeconfig fetch and normalization
- `kubectl` connectivity verification
- Local VM inventory observation across Colima, VirtualBox, VMware Fusion, and Vagrant
- One-click profile creation from detected multi-node VM environments
- Built-in local DNS responder via /etc/resolver for zero-prompt record updates and full Safari compatibility
- In-app demo mode for trying ClusterDeck without host hypervisors

ClusterDeck is not intended to become a general Kubernetes administration console.

## Infrastructure & VM Inventory

ClusterDeck incorporates the multi-provider VM inventory capabilities previously developed in InfraDeck ([ADR-0008](docs/adr/0008-vm-inventory-environment-source.md)). It observes local virtual machines and environments, presents resource capacity totals (CPU, RAM, disk in GiB), and enables a one-click "Set up cluster" flow that auto-saves a ready-to-connect profile.

### Provider Readiness

Install only the providers you use. ClusterDeck executes discovery commands read-only and bounded (10s timeout, 2 MiB stream caps, no shell).

| Provider | Discovery source | Current data | Limitations |
| --- | --- | --- | --- |
| Colima | `colima list --json` | Profile, state, CPU, RAM, disk capacity, data-disk usage, creation time, advertised address | Kubernetes status comes from the shared detection below |
| VirtualBox | `VBoxManage list vms`, `showvminfo`, `showmediuminfo`, `guestproperty` | Registered VM, UUID, state, CPU, RAM, disk capacity/usage, creation time; guest IPs while running | IP only when the guest reports one |
| VMware Fusion | bundled `vmrun -T fusion list`, VMX files | Running VMs, CPU, RAM, VMDK disk capacity/usage, creation time; guest IP via `getGuestIPAddress` | Stopped standalone VMs are not listed; IP needs running VMware Tools |
| Vagrant | `vagrant global-status`, `.vagrant/.../id`, `vagrant ssh-config` | Project, state, orchestrator/runtime relationship; VMX/disk data for VMware; static or SSH-config address | VMware hosts prefer static IP, then private IP probed over the SSH-config endpoint, then SSH-config address and inventory IP; other providers retain their existing address order. An absolute VMware `.vmx` machine ID is accepted only when contained in that machine directory. Legacy `vagrant-<project>` profiles are adopted in place only with exact host-name and project-local key evidence. Missing project or `.vagrant` data is marked `stale`; unsupported providers are skipped |

Kubernetes status for any machine with an IP is derived from kubeconfig server hosts and a 500 ms TCP probe of port 6443 (`kubeconfig server`, `API server reachable (6443)`, `not detected`, or `unknown` without an IP); credentials are never read.

> **Note on Standalone CLI:** The standalone `infradeck` CLI was folded into ClusterDeck's backend and deliberately omitted as an independent binary to avoid widening the public Rust library crate API; synthetic inventory exploration is available directly in the desktop app via **Demo mode**.

## Settings: Browser and Terminal

The **Settings** screen (sidebar, or `⌘,`) lets you pick which installed **browser** opens URLs and which installed **terminal** opens SSH sessions and VM shells. Only apps actually installed on your Mac are offered (use the rescan button after installing one); "System default" / "Terminal (default)" keeps the previous behavior, and a choice that is no longer installed falls back to it with a notice. The release page and Finder reveals always use the system default.

- Browsers: Safari, Chrome, Firefox, Edge, Brave, Arc, Vivaldi, Opera, Whale, Orion, Zen.
- Terminals: Terminal, iTerm2, Ghostty, WezTerm, kitty, Alacritty, Tabby. With a non-default terminal, SSH sessions run `ssh <alias>` through the `Include ~/.clusterdeck/ssh/*.conf` block.
- Stored in `~/.clusterdeck/settings.json` (mode `0600`) as app bundle ids.
- The VM "context shell" keeps its `kubectl` alias only in Terminal and iTerm2; other terminals get the exported `DOCKER_CONTEXT` only.

## First Verified Success

For a new environment, the product outcome is not merely that the desktop app starts. A Profile has reached **first verified success** when the same workflow proves all three layers:

1. **SSH** — ClusterDeck can reach the selected host, directly or through the configured bastion.
2. **kubeconfig** — the remote kubeconfig is fetched and normalized into the local Profile without exposing credentials in logs or documentation.
3. **Kubernetes API** — the resulting context can make a real API call such as `kubectl get nodes`.

A useful manual cross-check while developing is:

```bash
ssh <profile-host> true
kubectl --context <normalized-context> get nodes
```

If SSH succeeds but the Kubernetes API fails, treat that as a partial connection rather than a successful Profile. See the architecture and MVP design documents for the boundary between discovery, SSH bootstrap, kubeconfig handling, and Kubernetes verification.

## Development

Requires macOS 14+, Xcode (Swift 6), and a Rust toolchain.

```bash
make dev        # build ClusterDeck.app and launch it
make release    # ad-hoc signed .app and .dmg in dist-app/
```

An ad-hoc signature changes with every build, so macOS asks for privacy permissions (for example, access to a key in `~/Documents`) again after each rebuild. To keep those grants across local rebuilds, sign with a stable identity from your keychain: `CLUSTERDECK_SIGN_IDENTITY="<name>" make dev` (list identities with `security find-identity -v -p codesigning`).

Validation (the local gate; CI runs the same stages):

```bash
make verify     # cargo fmt/clippy/test, swift test, app build
```

## Documentation Map

- [Architecture](docs/ARCHITECTURE.md) — workstation access layers and component boundaries
- [MVP Design](docs/03-mvp-design.md) — intended MVP behavior and design detail
- [Local DNS](docs/LOCAL-DNS.md) — built-in loopback DNS responder, per-zone /etc/resolver configuration, and troubleshooting
- [Contributing](CONTRIBUTING.md) — contribution workflow
- [Security](SECURITY.md) — vulnerability reporting and security policy
- [Repository Engineering Rules](AGENTS.md) — repository-local engineering contract

When an implementation detail and an older design note disagree, current source and explicitly verified behavior take precedence; update the design document in the same change when the architecture boundary changes.

## Public Repository Safety

This is a public repository. All examples, tests, screenshots, and documentation must use placeholder infrastructure data only. Never commit passwords, private keys, bearer tokens, kubeconfigs, certificates, or real internal addresses.

## Contributing / Feedback

External feedback is especially useful for environments with changing VM addresses, bastions, and remote kubeconfigs. Report reproducible failures through GitHub Issues and include only sanitized infrastructure details.

## License

Apache License 2.0. See [LICENSE](LICENSE).
