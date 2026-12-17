#!/usr/bin/env bash
# Run from the repository root or its Python source subset in the Nix check.
set -euo pipefail

# Kernel modules must load bindings through the active plugin list.
ruff check --isolated --no-cache --select TID251 --extend-exclude albedo_plugins \
  --config 'lint.flake8-tidy-imports.banned-api."albedo_plugins".msg="Load optional plugins through the session bindings."' python
roots="$PWD/python"
for portion in "$PWD/python/bindings/"*/albedo_plugins; do
  if [[ -d "$portion" ]]; then roots="$roots:${portion%/*}"; fi
done
for directory in "$PWD/python/runtime/"*/; do
  if [[ -d "$directory" ]]; then roots="$roots:${directory%/}"; fi
done
PYTHONPATH="$roots" lint-imports --no-cache
