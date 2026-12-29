#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_build=$(mktemp -d)
trap 'rm -rf "$test_build"' EXIT
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
  MiniWatts/Core/Archive/*.swift Tests/BatteryArchiveTests.swift -o "$test_build/archive-tests"
"$test_build/archive-tests"
