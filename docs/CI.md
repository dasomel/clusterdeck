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

Release packaging (`scripts/build-app.sh`, ad-hoc signed `.app` and `.dmg`) runs from the tag-triggered release workflow (`v*` tags), separate from PR verification. The workflow gates the release in this order; a failure stops everything after it:

1. **Version**: `scripts/check-release-version.sh <tag>` requires the tag to be `v` + the `[workspace.package]` version in `Cargo.toml` (the single source, also written into `Info.plist` by `build-app.sh`), with matching `Cargo.lock` entries and a `## [X.Y.Z]` section in `CHANGELOG.md`.
2. **Tests**: the whole CI `Verify` job (reused via `workflow_call`).
3. **Draft release**: created only after 1 and 2 pass; a tag containing `-` (e.g. `v1.0.0-rc.1`) is created as a pre-release.
4. **Build** `aarch64` and `x64`, then `scripts/smoke-app.sh` before upload: checks the `Info.plist` versions (Apple's keys hold the numeric base, e.g. `1.0.0` for `1.0.0-rc.1`; `ClusterDeckVersion` holds the full version) and that `--dns-responder-selftest` prints its success token. `x64` runs under Rosetta; without it the launch is skipped with a `SKIPPED` log line.
5. **Checksums**: `SHA256SUMS.txt`, computed from the uploaded `.dmg` assets, is added to the draft.

The release stays a draft until it is published manually. Verify a download with `shasum -a 256 -c SHA256SUMS.txt --ignore-missing`.

Developer ID signing and notarization remain undefined.

## Security

CI must not require production credentials, SSH private keys, kubeconfigs, or real infrastructure access. Tests must use placeholders, mocks, or local fixtures.
