#!/usr/bin/env bash
# Build the pairing helper (albedo-iroh) and print its path. The gate, the
# direct e2e runner, and the pairing contract all take the helper from here, so
# they find the binary this build wrote, wherever CARGO_TARGET_DIR sends it.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
manifest="$root/native/iroh/Cargo.toml"
cargo build --quiet --locked --manifest-path "$manifest" --bin albedo-iroh >&2
# Cargo's own answer, which honours CARGO_TARGET_DIR and .cargo/config.toml.
target="$(cargo metadata --format-version 1 --no-deps --locked --manifest-path "$manifest" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')"
helper="$target/debug/albedo-iroh"
if [[ ! -x $helper ]]; then
  echo "test/iroh-helper.sh: cargo built albedo-iroh but $helper is missing" >&2
  exit 1
fi
echo "$helper"
