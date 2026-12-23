#!/bin/bash
# Fetch the exact reviewed Sparkle binary distribution. Never use an unpinned latest asset.
set -euo pipefail
SPARKLE_DIR="${1:?Pass a cache directory}"
mkdir -p "$SPARKLE_DIR"
ARCHIVE="$SPARKLE_DIR/Sparkle-2.11.0.tar.xz"
if [ ! -f "$ARCHIVE" ]; then
    curl --fail --location --retry 2 'https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-2.11.0.tar.xz' -o "$ARCHIVE"
fi
printf '%s  %s\n' 34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e "$ARCHIVE" | shasum -a 256 -c - >&2
mkdir -p "$SPARKLE_DIR/distribution"
tar -xJf "$ARCHIVE" -C "$SPARKLE_DIR/distribution"
printf '%s\n' "$SPARKLE_DIR/distribution"
