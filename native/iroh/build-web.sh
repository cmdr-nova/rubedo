#!/usr/bin/env bash
# Build the browser ESM package. The caller supplies Rust with wasm32 std and
# the same wasm-bindgen CLI version as the crate in Cargo.lock.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")" && pwd)
output=${1:-"$root/web-dist"}
target=${CARGO_TARGET_DIR:-"$root/target"}
mkdir -p -- "$output"
export CC_wasm32_unknown_unknown=${CC_wasm32_unknown_unknown:-clang}
export AR_wasm32_unknown_unknown=${AR_wasm32_unknown_unknown:-llvm-ar}
cargo build --manifest-path "$root/Cargo.toml" --target-dir "$target" \
  --locked --release --lib --target wasm32-unknown-unknown
wasm-bindgen --target web --out-dir "$output" \
  "$target/wasm32-unknown-unknown/release/albedo_iroh.wasm"
