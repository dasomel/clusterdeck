.PHONY: help verify format fmt lint test swift-test build bindings dev release dmg clean evidence research-check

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
