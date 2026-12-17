#!/usr/bin/env bash
# Run from the repository root or its Python source subset in the Nix check.
set -euo pipefail

# Kernel modules must load bindings through the active plugin list.
ruff check --isolated --no-cache --select TID251 --extend-exclude albedo_plugins \
  --config 'lint.flake8-tidy-imports.banned-api."albedo_plugins".msg="Load optional plugins through the session bindings."' python
PYTHONPATH="$PWD/python" lint-imports --no-cache
