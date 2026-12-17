#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

xcrun swift-format lint --strict --recursive Package.swift Sources Tests
swift test
# Mirrors CI: catch optimizer-only compile failures in the shipped
# configuration. Set SKIP_RELEASE_BUILD=1 for a faster local loop.
if [[ "${SKIP_RELEASE_BUILD:-0}" != "1" ]]; then
    swift build -c release --product ShipNotes
fi
git diff --check
