# ADR-0016: Rust Core + SwiftUI Native Shell

- Status: Accepted (implemented; supersedes the shell choice in ADR-0001)
- Date: 2026-12-17

## Context

ADR-0001 chose Tauri 2 + React as the shell for a macOS-first tool. The product is, and is
intended to stay, macOS-only (Keychain trust, `/etc/resolver` + LaunchAgent, Finder/Terminal
integration, `macos-15` release). The WebView + Node/Vite toolchain therefore buys cross-platform
reach we do not use, while limiting native UX (menu-bar extra, popovers, system theming) and
costing memory and startup time.

The Rust side is already well separated: `services/` has no Tauri dependency. Only `commands/`
(63 `#[tauri::command]` functions, ~5k lines of orchestration) touches Tauri, and only through
`tauri::State<Guard>` and `WebviewWindow` label checks.

The reference architecture is a separate project, `tether-monitor` (Rust core + FFI + SwiftUI via
SwiftPM), used for structure only.

## Decision

Move to **Rust core + SwiftUI shell**:

```text
SwiftUI (Swift 6)  ->  Swift bridge  ->  clusterdeck-ffi (UniFFI)  ->  clusterdeck-core (pure Rust)
```

- `crates/clusterdeck-core`: all services and command orchestration; no `tauri`, no FFI types.
- `crates/clusterdeck-ffi`: **UniFFI** bindings (not a hand-written C-ABI). One async
  `invoke(command, args_json) -> json` entry point plus `startup()` / `shutdown()` cover the whole
  command surface. Core types already carry the serde contract the Tauri IPC used, so Swift
  decodes them with `Codable` instead of re-declaring ~100 records as UniFFI types (which would
  mean annotating the core with FFI derives). Trade-off: command names and argument keys are
  string-typed at the boundary; the Swift `ClusterDeckAPI` wrapper is the single typed layer and
  is covered by tests. Typed UniFFI records can replace individual commands later without
  touching the screens. `uniffi.toml` sets `default_isolation = "nonisolated"` for Swift 6.
- `macos/ClusterDeckApp`: SwiftPM SwiftUI app (`MenuBarExtra` + main window).
- Rust keeps ownership of filesystem, process, SSH, kubeconfig and network-sensitive operations;
  SwiftUI is presentation only. Every rule in `AGENTS.md` (validation sinks, `CommandRunner`,
  SSHPASS via env, marked-block ownership of shared files) is unchanged and lives in the core.
- Lifecycle hooks move with the shell: startup (orphan-tunnel reap, tunnel restore, local-DNS
  startup task) and shutdown (`tunnel::global().stop_all`, ADR-0009) are exposed as core
  `startup()` / `shutdown()` and called from `NSApplicationDelegate`.
- The window-label check gating service-login/clipboard commands becomes a `caller: &str`
  parameter on the core functions, so `require_main_caller` and its tests stay in the core. The
  Tauri wrapper passes `window.label()`; the SwiftUI shell passes `"main"` from its single
  primary window. ADR-0014's rule (reveal only on explicit user action, nothing persisted or
  logged) is unchanged; the shell must only call `reveal_endpoint_login` from a user gesture.
- **The app binary is also the local-DNS responder** (ADR-0011): the `com.clusterdeck.dns`
  LaunchAgent runs a copy of it as `--dns-responder ...`, and the core runs
  `--dns-responder-selftest` against the running binary before installing it. The shell must call
  `run_cli_mode(argv[1...])` from `main.swift` BEFORE creating any UI and exit with its code when it
  is not `-1`. Skipping this makes the self-test launch another full GUI whose `startup()` launches
  the next one (an unbounded respawn loop, observed during bring-up), and would install a GUI
  binary as the DNS agent. Covered by `run_cli_mode` tests in `clusterdeck-ffi`.
- `startup()`, `shutdown()` and `invoke` run the core on their own task: a Rust panic must surface
  as an error (or a log line for the two non-throwing hooks), never as an unexpected-error abort of
  the whole app.
- Design tokens: `design/design-tokens.json` generates a Swift theme at build time so the
  OpenForge palette stays the single source.

## Phases

1. **Core split** (no behaviour change): Cargo workspace; `services/` -> `clusterdeck-core`;
   commands remain in the Tauri crate. *Done.*
2. **Command extraction**: move command bodies into core as plain `async fn` (replace
   `tauri::State<G>` with `&G`); the Tauri crate keeps thin `#[tauri::command]` wrappers.
   Re-narrow the `pub(crate)` items widened in phase 1. *Done* (63 commands; the core has no
   `tauri` in its dependency tree).
3. **UniFFI + SwiftUI**: `clusterdeck-ffi`, SwiftPM app, all five screens, `MenuBarExtra`,
   `.app`/`.dmg` bundling with ad-hoc signing (`scripts/build-app.sh`), CI on `macos-15`. *Done.*
4. **Tauri removal**: `src-tauri`, `src/`, `pnpm`/Vite and the Node toolchain deleted;
   `make verify` = fmt + clippy + Rust tests + `swift test` + `.app` build. *Done.*

Each phase keeps `make verify` green and ships independently.

## Consequences

Positive: native menu-bar UX, no WebView/Node, lower memory and faster start, one core reused by
the app and any CLI.

Trade-offs: all five screens and the modals are rewritten in SwiftUI; macOS-only becomes
permanent; UniFFI adds a code-generation step to the build; the updater (ADR-0013) and release
workflow must be reworked for a non-Tauri bundle.

## Non-goals

Not a Kubernetes administration console, and no change to the Discovery -> Bootstrap -> SSH ->
kubeconfig -> Verify workflow.
