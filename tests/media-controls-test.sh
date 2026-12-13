#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d /private/tmp/just-aloud-media-test.XXXXXX)"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/config" "$TEST_ROOT/modules"
xcrun swiftc -DTESTING -module-cache-path "$TEST_ROOT/modules" "$ROOT/JustAloud.swift" -o "$TEST_ROOT/test"
JUST_ALOUD_CONFIG_DIR="$TEST_ROOT/config" JUST_ALOUD_TEST_RUNTIME_DIR="$TEST_ROOT" "$TEST_ROOT/test" --test-media-commands
