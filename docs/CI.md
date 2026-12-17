# ClusterDeck CI

## Purpose

GitHub Actions is the baseline verification gate for changes to ClusterDeck.

CI runs on macOS because ClusterDeck is a macOS-only Rust core + SwiftUI application (ADR-0016).

## Checks

Pull requests and pushes to `main` run:

1. Rust formatting (`cargo fmt --check`)
2. Rust linting (`cargo clippy -D warnings`)
3. Rust tests
4. Swift tests for the SwiftUI app (`make swift-test`, regenerates the UniFFI bindings). CI runs them on `macos-15` with Xcode 16.4 (Swift 6.1.x), which is stricter than a current local Xcode; run `make swift-test-ci` with Xcode 16.4 installed (`xcodes install 16.4`, needs an Apple ID) to reproduce CI's compiler. An open-source Swift 6.1.2 toolchain alone does not work: it cannot build against the macOS 26/27 SDKs.
5. App build and ad-hoc signing (`make build`)

## Dependencies

Rust dependencies are pinned by the committed `Cargo.lock`. The SwiftUI package has no third-party Swift dependencies; the UniFFI Swift bindings are generated at build time (`scripts/gen-bindings.sh`) and are not committed.

## Release builds

Release packaging (`scripts/build-app.sh`, ad-hoc signed `.app` and `.dmg`) runs from the tag-triggered release workflow, separate from PR verification. Developer ID signing and notarization remain undefined.

## Security

CI must not require production credentials, SSH private keys, kubeconfigs, or real infrastructure access. Tests must use placeholders, mocks, or local fixtures.
