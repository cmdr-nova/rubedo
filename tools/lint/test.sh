#!/usr/bin/env bash
# Run parser-based boundary rule tests without a daemon or extra dependencies.
set -euo pipefail
cd "$(dirname "$0")"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/boundary" "$fixture/text" "$fixture/estimates" "$fixture/registration" "$fixture/storage" "$fixture/capability" "$fixture/packages"
gleam run -m extension_boundary_test -- "$fixture/boundary"
gleam run -m package_rules_test -- "$fixture/packages"
gleam run -m process_registration_test -- "$fixture/registration"
gleam run -m storage_rules_test -- "$fixture/storage"
gleam run -m capability_rules_test -- "$fixture/capability"
gleam run -m text_decisions_test -- "$fixture/text"
gleam run -m token_estimates_test -- "$fixture/estimates"
