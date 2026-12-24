# ClusterDeck MVP Design

## 1. Direction

ClusterDeck follows a local-desktop pattern: a pure-Rust core owns native/system operations and a native SwiftUI shell owns the interface, joined by a UniFFI boundary (ADR-0016). The MVP originally shipped on Tauri v2 + React; that shell was replaced without changing the workflow or the core.

ClusterDeck is intentionally much smaller. The initial app is a connection switcher, not a Kubernetes management console.

## 2. MVP workflow

```text
Profile
  ↓
Host discovery / host selection
  ↓
SSH probe
  ↓
Optional password bootstrap
  ↓
SSH public-key verification
  ↓
SSH alias / ProxyJump configuration
  ↓
Control-plane selection
  ↓
Remote kubeconfig fetch
  ↓
Endpoint + context normalization
  ↓
Local kubeconfig profile
  ↓
kubectl connectivity check
```

## 3. Directory structure

```text
clusterdeck/
├── crates/
│   ├── clusterdeck-core/        # pure Rust: services/ (native/system integration) + commands/ (orchestration)
│   │   └── src/{lib.rs, lifecycle.rs, commands/, services/}
│   └── clusterdeck-ffi/         # UniFFI boundary: invoke(command, json), startup(), shutdown()
├── macos/ClusterDeckApp/        # SwiftUI shell (SwiftPM): Models, API, Theme, State, Screens, Components
├── scripts/                     # gen-bindings.sh, build-app.sh (.app/.dmg)
├── docs/
│   ├── ARCHITECTURE.md
│   ├── SECURITY.md
│   └── 03-mvp-design.md
├── Cargo.toml                   # workspace and single product version
└── Makefile                     # make verify / dev / release
```

## 4. Shell structure

The UI deliberately follows a compact macOS utility pattern rather than a large platform console. It is presentation only (`macos/ClusterDeckApp/Sources/ClusterDeckApp/`).

```text
MainWindow (NavRail) + menu-bar extra
├── Overview
├── Clusters         profile list + detail: Nodes / Endpoints / Trust / Kubeconfig tabs
├── Infrastructure   VM inventory + Local Runtime panel
├── Kubeconfig
└── Settings
```

```text
API/          typed calls over the UniFFI dispatcher
Models/       Codable mirrors of core types
State/        observable stores
Screens/      one directory per screen
Components/   profile editor and confirmation sheets
Support/      presentation logic
Theme/        design tokens and shared views
```

## 5. Rust backend structure

Rust is the system boundary. Shell (SwiftUI) code must not execute SSH, kubectl, filesystem writes, or credential handling directly.

```text
commands/
  app.rs             app metadata
  profiles.rs        profile CRUD/load/save
  connection.rs      high-level connection workflow (SSH, kubeconfig fetch/backup/merge)
  local_runtime.rs   detect_local_hosts (Colima/Lima/Vagrant: Profile prefill + Local Runtime panel)
  ca_trust.rs        discover/trust/replace/remove CA trust status (private CA local trust)
  inventory.rs       discover_inventory, create_profile_from_environment (Infrastructure VM inventory)

services/
  process.rs         executable discovery + async command runner
  config.rs          Profile/Host/Bastion/kubeconfig domain types
  local_runtime.rs   local VM detection (Colima/Lima/Vagrant), incl. arch/CPU/memory/disk/Docker
                      context, for Profile-editor prefill and the Local Runtime panel
  k8s_endpoints.rs   Kubernetes API endpoint discovery (APISIX/Ingress/Istio/Gateway API/Service)
  ca_trust.rs        CA discovery, fingerprinting, and macOS login-keychain trust (private CA local trust)
  inventory/         multi-provider VM inventory (Colima/VirtualBox/VMware Fusion/Vagrant), identity
                      reconciliation, and environment profile generation (ADR-0008)
```

See [ARCHITECTURE.md](ARCHITECTURE.md) sections 14-17 for the local runtime
detection, Kubernetes endpoint discovery, private CA local trust, and infrastructure VM inventory features.

The existing process helper intentionally searches common macOS paths because bundled `.app` processes do not necessarily inherit the user's login-shell PATH. This follows the same defensive pattern used by KubeMetal.

## 6. Process execution policy

For MVP, prefer mature system tools:

- `ssh`
- `ssh-copy-id` when available
- `kubectl`

Do not implement a complete SSH protocol stack in the first release.

The Rust backend should:

- resolve executables using known macOS paths;
- use asynchronous process execution;
- capture stdout/stderr separately;
- never print passwords/private keys/kubeconfig payloads;
- return structured results to the UI.

## 7. Profile domain

A Profile is the user-facing environment identity. IP addresses are mutable attributes.

```yaml
profiles:
  cka-lab:
    name: CKA Lab
    hosts:
      - name: cka-m1
        address: 192.0.2.10
        user: root
        port: 22
        identity_file: ~/.ssh/cka
      - name: cka-w1
        address: 192.0.2.11
        user: root
        port: 22
        identity_file: ~/.ssh/cka
    bastion: null
    kubeconfig:
      remote_path: /etc/kubernetes/admin.conf
      control_plane: cka-m1
      local_path: ~/.clusterdeck/kubeconfigs/cka-lab.yaml
      context: cka-lab
```

Example addresses are documentation-only placeholders.

## 8. Local state

The MVP uses files instead of a database:

```text
~/.clusterdeck/
├── profiles.yaml
├── ssh/
│   └── <profile>.conf
└── kubeconfigs/
    └── <profile>.yaml
```

The application should never require a repository checkout to operate.

## 9. UI state machine

A Profile should expose explicit stages:

```text
Discovered
   ↓
SSH Ready
   ↓
kubeconfig Synced
   ↓
Kubernetes Verified
```

Failures should identify the stage rather than showing one generic connection error.

## 10. KubeMetal-derived implementation conventions

The KubeMetal project provides useful conventions to reuse conceptually:

- Rust core + SwiftUI shell over UniFFI.
- Application lifecycle hooks (`startup`/`shutdown`) live in the core, called by the shell.
- `commands/` for the orchestration entry points the shell invokes.
- `services/` for native process/system integration.
- Explicit CLI path resolution for packaged macOS apps.
- Feature-oriented SwiftUI screens as the UI grows.
- Documentation separated into proposal, requirements, MVP, architecture, and security concerns.

ClusterDeck should not copy KubeMetal-specific infrastructure logic, commands, or application features. The reuse is structural and architectural only.

## 11. First implementation sequence

1. Make the app build and launch on Apple Silicon macOS. — implemented
2. Replace sample profile data with `~/.clusterdeck/profiles.yaml`. — implemented
3. Implement SSH host probe and retry. — implemented
4. Implement optional password bootstrap and key verification. — implemented
5. Generate ClusterDeck-owned SSH aliases. — implemented
6. Implement control-plane kubeconfig fetch and normalization. — implemented
7. Implement local kubeconfig storage. — implemented
8. Implement Kubernetes verification. — implemented
9. Add Bastion/ProxyJump workflow. — implemented
10. Add IP discovery and richer status refresh.
