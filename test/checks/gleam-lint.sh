#!/usr/bin/env bash
# The default profile is the commit check; review and audit are opt-in.
# albedo-lint is glinter plus albedo's rules from tools/lint.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
project="$scratch"
profile="$root/apps/albedo/gleam.toml"
case "${1:-}" in
--review)
  profile="$root/test/manual/glinter-review.toml"
  shift
  ;;
--all)
  profile="$root/test/manual/glinter-all.toml"
  shift
  ;;
esac
cp "$profile" "$project/gleam.toml"
for directory in apps packages extensions tools vendor; do
  ln -s "$root/$directory" "$project/$directory"
done
# A dev shell reused after tools/lint changed carries the old rules, so the
# tree being checked builds its own linter when nix can. Ephemeral CI shells
# pre-bind ALBEDO_LINT_BIN from the checked-out flake.
lint="${ALBEDO_LINT_BIN:-albedo-lint}"
if [[ -z ${ALBEDO_LINT_BIN:-} ]] && command -v nix >/dev/null 2>&1 &&
  built="$(nix build --no-link --print-out-paths "$root#albedo-lint" 2>/dev/null)"; then
  lint="$built/bin/albedo-lint"
fi
# glinter reads only Gleam. This checks Erlang sources for process-wide
# registrations and verifies the Gleam allow-lists have no stale entries.
"$lint" --erlang-registrations --project "$root"
"$lint" --check-allowlists --project "$root"
"$lint" --project "$project" "$@"
