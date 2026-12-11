#!/usr/bin/env bash
# Exit 0 if any given git pathspec changed in this CI run (or if the range
# cannot be determined, or on a manual run); exit 1 when none changed.
set -euo pipefail

if [ "${TANGLED_PIPELINE_KIND:-}" = "manual" ]; then
  exit 0
fi

ensure_commit() {
  local rev="$1"
  git cat-file -e "${rev}^{commit}" 2>/dev/null && return 0
  git fetch --quiet --depth=1 origin "$rev" 2>/dev/null || true
  git cat-file -e "${rev}^{commit}" 2>/dev/null
}

base=""
if [ "${TANGLED_PIPELINE_KIND:-}" = "push" ]; then
  old="${TANGLED_OLD_SHA:-}"
  if [ -n "$old" ] && [ "$old" != "0000000000000000000000000000000000000000" ] &&
    ensure_commit "$old"; then
    base="$old"
  else
    if ! git rev-parse --verify -q HEAD^ >/dev/null 2>&1; then
      git fetch --quiet --deepen=1 origin 2>/dev/null || true
    fi
    if git rev-parse --verify -q HEAD^ >/dev/null 2>&1; then
      base="HEAD^"
    fi
  fi
else
  if ! git show-ref --verify --quiet refs/remotes/origin/main; then
    git fetch --quiet --depth=50 origin main 2>/dev/null || true
  fi
  if git show-ref --verify --quiet refs/remotes/origin/main; then
    base="$(git merge-base origin/main HEAD 2>/dev/null || true)"
  fi
fi

if [ -z "$base" ] || ! git rev-parse --verify -q "$base" >/dev/null; then
  exit 0
fi

if git diff --quiet "$base" HEAD -- "$@"; then
  exit 1
fi
exit 0
