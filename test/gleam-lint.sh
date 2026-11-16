#!/usr/bin/env bash
# The default profile is the commit check; review and audit are opt-in.
# albedo-lint is glinter plus albedo's rules from tools/lint.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root"
scratch=""
trap 'if [[ -n "$scratch" ]]; then rm -rf "$scratch"; fi' EXIT
profile=""
case "${1:-}" in
--review)
  profile="glinter-review.toml"
  shift
  ;;
--all)
  profile="glinter-all.toml"
  shift
  ;;
esac
if [[ -n $profile ]]; then
  scratch="$(mktemp -d)"
  project="$scratch"
  cp "$root/test/manual/$profile" "$project/gleam.toml"
  ln -s "$root/src" "$project/src"
  ln -s "$root/test" "$project/test"
fi
# A dev shell reused after tools/lint changed carries the old rules, so the
# tree being checked builds its own linter when nix can.
lint=albedo-lint
if command -v nix >/dev/null 2>&1 &&
  built="$(nix build --no-link --print-out-paths "$root#albedo-lint" 2>/dev/null)"; then
  lint="$built/bin/albedo-lint"
fi
# glinter reads only Gleam. This checks SDK and extension Erlang sources for
# process-wide registrations outside the reviewed allow-list.
"$lint" --erlang-registrations --project "$root"
"$lint" --project "$project" "$@"
