.PHONY: help verify format fmt lint test swift-test swift-test-ci build bindings dev release dmg clean evidence research-check

SWIFT_PKG := macos/ClusterDeckApp
LIBDIR := $(CURDIR)/target/release

help:
	@echo "verify     - run the full CI-equivalent gate (format+lint+test+swift-test+build)"
	@echo "evidence   - run verify stages and append sanitized JSONL timing/result records (docs/research-evidence.md)"
	@echo "research-check - validate research/evidence against the OpenForge v1 schema"
	@echo "format     - check Rust formatting (no changes written)"
	@echo "fmt        - apply Rust formatting"
	@echo "lint       - cargo clippy -D warnings (whole workspace)"
	@echo "test       - cargo test (whole workspace, all targets/features)"
	@echo "bindings   - build the FFI static library and regenerate the UniFFI Swift bindings"
	@echo "swift-test - swift test for the SwiftUI app (regenerates bindings first)"
	@echo "build      - build ClusterDeck.app (release, ad-hoc signed, no .dmg)"
	@echo "dev        - build ClusterDeck.app and launch it"
	@echo "release    - build ClusterDeck.app and the .dmg for this machine's architecture"
	@echo "clean      - remove Rust, SwiftPM and app build artifacts"

verify: format lint test swift-test build

format:
	cargo fmt --all -- --check

fmt:
	cargo fmt --all

lint:
	cargo clippy --workspace --all-targets --all-features -- -D warnings

test:
	cargo test --workspace --all-targets --all-features

bindings:
	./scripts/gen-bindings.sh

swift-test: bindings
	swift test --package-path $(SWIFT_PKG) -Xlinker -L$(LIBDIR)

# Swift tests with the same Xcode as CI (macos-15 image default: Xcode 16.4, Swift 6.1.x). A newer local
# toolchain accepts code that CI's compiler rejects (e.g. non-Sendable generic results). Install it with
# `xcodes install 16.4` (needs an Apple ID); override the path with CI_XCODE=/path/to/Xcode.app.
CI_XCODE ?= /Applications/Xcode_16.4.app
swift-test-ci:
	@test -d "$(CI_XCODE)" || { echo "CI Xcode not found at $(CI_XCODE); see docs/CI.md" >&2; exit 1; }
	DEVELOPER_DIR="$(CI_XCODE)/Contents/Developer" $(MAKE) swift-test

build:
	./scripts/build-app.sh --no-dmg

dev: build
	open dist-app/ClusterDeck.app

release:
	./scripts/build-app.sh --dmg

dmg: release

clean:
	cargo clean
	rm -rf $(SWIFT_PKG)/.build dist-app

evidence:
	./scripts/collect-evidence.sh

research-check:
	python3 scripts/research/check-research-evidence.py
