#!/usr/bin/env bash
# Run parser-based boundary rule tests without a daemon or extra dependencies.
set -euo pipefail
cd "$(dirname "$0")"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/boundary" "$fixture/registration" "$fixture/storage" "$fixture/capability"
gleam run -m extension_boundary_test -- "$fixture/boundary"
gleam run -m process_registration_test -- "$fixture/registration"
gleam run -m storage_rules_test -- "$fixture/storage"
gleam run -m capability_rules_test -- "$fixture/capability"
