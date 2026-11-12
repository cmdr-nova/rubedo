#!/usr/bin/env bash
# Run parser-based boundary rule tests without a daemon or extra dependencies.
set -euo pipefail
cd "$(dirname "$0")"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
gleam run -m extension_boundary_test -- "$fixture"
