#!/usr/bin/env bash
# Run parser-based boundary rule tests without a daemon or extra dependencies.
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
if command -v flock >/dev/null 2>&1; then
  mkdir -p "$root/build"
  flock "$root/build/.hex-download.lock" gleam deps download
fi
gleam test -- "$fixture"
