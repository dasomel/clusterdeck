#!/usr/bin/env bash
# Regenerates docs/screenshots/*.png from the fixtures in ScreenshotTests.swift (no real profile data).
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/gen-bindings.sh
CLUSTERDECK_SCREENSHOTS=1 swift test --package-path macos/ClusterDeckApp \
  -Xlinker -L"$PWD/target/release" --filter ScreenshotTests
