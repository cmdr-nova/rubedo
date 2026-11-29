#!/usr/bin/env bash
# Install the wasm-bindgen CLI that build-web.sh needs. It must be the version
# Cargo.lock pins for the crate, so it is read from there. Nothing is installed
# when that version is already on PATH. The caller picks the Rust toolchain,
# for example with RUSTUP_TOOLCHAIN.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")" && pwd)
version=$(sed -n '/^name = "wasm-bindgen"$/{n;s/^version = "\(.*\)"$/\1/p;}' "$root/Cargo.lock")
test -n "$version"
if [ "$(wasm-bindgen --version 2>/dev/null)" != "wasm-bindgen $version" ]; then
  cargo install --locked --force --version "$version" wasm-bindgen-cli
fi
