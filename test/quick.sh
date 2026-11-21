#!/usr/bin/env bash
# The static checks: formatters, linters, type checks and the generated-code
# checks. Seconds, no daemon. test.sh runs it first.
#
# Run it before every commit. jj never runs git hooks, so pre-commit does not
# guard a `jj commit`; this script is the hook for those.
set -euo pipefail
cd "$(dirname "$0")/.."

source test/resources.sh

# treefmt runs the formatters and linters configured in nix/treefmt.nix.
# It rewrites what it fixes and fails when it had to, so commit the result.
nix fmt -- --fail-on-change --no-cache
ty check
uv lock --check --offline --no-python-downloads --project python
test/gleam-lint.sh
test/packages.sh check
go -C cli/tools/apigen run . -check
test -d web/node_modules || npm --prefix web ci --no-audit --no-fund
npm --prefix web run generate:check
test/property_wrappers.py
go -C cli vet ./...
