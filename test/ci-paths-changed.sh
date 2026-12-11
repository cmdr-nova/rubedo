#!/usr/bin/env bash
# Exit 0 if any given git pathspec changed in this CI run (or if the range
# cannot be determined, or on a manual run); exit 1 when none changed.
set -euo pipefail

if [ "${TANGLED_PIPELINE_KIND:-}" = "manual" ]; then
  exit 0
fi

base=""
if [ "${TANGLED_PIPELINE_KIND:-}" = "push" ]; then
  base="${TANGLED_OLD_SHA:-}"
  if [ -z "$base" ] || [ "$base" = "0000000000000000000000000000000000000000" ] ||
    ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
    base="HEAD^"
  fi
elif git show-ref --verify --quiet refs/remotes/origin/main; then
  base="$(git merge-base origin/main HEAD 2>/dev/null || true)"
fi

if [ -z "$base" ] || ! git rev-parse --verify -q "$base" >/dev/null; then
  exit 0
fi

if git diff --quiet "$base" HEAD -- "$@"; then
  exit 1
fi
exit 0
