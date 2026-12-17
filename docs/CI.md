# ClusterDeck CI

## Purpose

GitHub Actions is the baseline verification gate for changes to ClusterDeck.

CI runs on macOS because ClusterDeck is a macOS-only Rust core + SwiftUI application (ADR-0016).

## Checks

Pull requests and pushes to `main` run:

1. Rust formatting (`cargo fmt --check`)
2. Rust linting (`cargo clippy -D warnings`)
3. Rust tests
4. Swift tests for the SwiftUI app (`make swift-test`, regenerates the UniFFI bindings)
5. App build and ad-hoc signing (`make build`)

## Dependencies

Rust dependencies are pinned by the committed `Cargo.lock`. The SwiftUI package has no third-party Swift dependencies; the UniFFI Swift bindings are generated at build time (`scripts/gen-bindings.sh`) and are not committed.

## Release builds

Release packaging (`scripts/build-app.sh`, ad-hoc signed `.app` and `.dmg`) runs from the tag-triggered release workflow, separate from PR verification. Developer ID signing and notarization remain undefined.

## Security

CI must not require production credentials, SSH private keys, kubeconfigs, or real infrastructure access. Tests must use placeholders, mocks, or local fixtures.
