#!/usr/bin/env bash
# Compile-only on purpose: `swift test` reads the login Keychain and triggers a macOS password prompt.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --build-tests
