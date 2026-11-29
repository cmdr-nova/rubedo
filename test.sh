#!/usr/bin/env bash
# The gate before a commit. ./test.sh runs every check but only the e2e tests
# the change touches (e2e/e2e_select.py picks them, and Go e2e only for a
# cli/ change, the web check only for a web/ change); ./test.sh --full runs everything, which CI does after a push to
# main.
#
# test/quick.sh runs first, then the other quick checks. Then the daemon is
# compiled once. Each suite writes its own log,
# which is printed only if that suite fails. The e2e suites boot their daemons
# from that one snapshot (ALBEDO_TEST_DAEMON) instead of through gleam, so none
# of them waits on the build lock `gleam test` holds for its whole run.
# test/manual is opt-in and not run here; those harnesses need a provider, a
# PTY, or artifacts from an earlier benchmark run.
set -euo pipefail
cd "$(dirname "$0")"
full=false
case "${1:-}" in
--full) full=true ;;
"") ;;
*)
  echo "usage: $0 [--full]" >&2
  exit 2
  ;;
esac
source test/resources.sh
export ALBEDO_NO_BROWSER=1
# gleam test walks test/ while the Python suites run; bytecode written into the
# tree can vanish mid-walk and fail it, so Python caches it outside.
export PYTHONPYCACHEPREFIX="${ALBEDO_TEST_TMP:-/tmp/albedo-tests}/pycache"
# a detached kernel a suite left behind ends soon after, not in an hour
export ALBEDO_KERNEL_GRACE_SECONDS=20

test/quick.sh
cargo test --quiet --release --locked --manifest-path native/render/Cargo.toml
cargo test --quiet --locked --manifest-path native/iroh/Cargo.toml
# the daemon asks the pairing helper about a relay before it saves one
cargo build --quiet --locked --manifest-path native/iroh/Cargo.toml --bin albedo-iroh
export ALBEDO_IROH_BIN="$PWD/native/iroh/target/debug/albedo-iroh"
native/render/install.sh
# the Python e2e suite drives the CLI through this binary
go -C cli build -o bin/ ./cmd/albedo...

scratch="${ALBEDO_TEST_TMP:-/tmp/albedo-tests}/gate-$$"
mkdir -p "$scratch"
# An interrupted gate still stops what it started before removing the snapshot.
trap 'test/reap-daemons.sh "$scratch" || true; rm -rf "$scratch"' EXIT
ALBEDO_TEST_DAEMON="$(test/snapshot-daemon.sh "$scratch/daemon")"
export ALBEDO_TEST_DAEMON

names=()
pids=()
log() {
  echo "$scratch/${1//[\/ ]/-}.log"
}
suite() {
  local name="$1"
  shift
  "$@" >"$(log "$name")" 2>&1 &
  names+=("$name")
  pids+=("$!")
}
failed=0
# Names the suites still running every 30 s, so a long quiet stretch (CI's log
# shows nothing until a suite ends) reads as progress rather than a stall.
ticker() {
  while sleep 30; do
    local running=()
    for i in "${!pids[@]}"; do
      if kill -0 "${pids[$i]}" 2>/dev/null; then
        running+=("${names[$i]}")
      fi
    done
    echo "... ${SECONDS}s, still running: ${running[*]}"
  done
}
# Waits for every suite started so far, printing each one's log if it failed.
settle() {
  ticker &
  local ticking=$!
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
      echo "ok      ${names[$i]}"
    else
      failed=1
      echo "FAILED  ${names[$i]}"
      cat "$(log "${names[$i]}")"
    fi
  done
  kill "$ticking"
  wait "$ticking" 2>/dev/null || true
  names=()
  pids=()
}

# Whether the change touches a path under $1, against main, staged or not, or new.
changed() {
  if [[ -d .jj && ! -e .git ]]; then
    {
      jj --ignore-working-copy --no-pager --color=never diff --name-only --from "trunk()"
      jj --ignore-working-copy --no-pager --color=never diff --name-only -r @
    } | grep "^$1" >/dev/null
  else
    {
      git diff --name-only origin/main...HEAD
      git diff --name-only HEAD
      git ls-files --others --exclude-standard
    } | grep "^$1" >/dev/null
  fi
}

suite "gleam test" sh -c 'cd apps/albedo && gleam test'
suite "workspace packages" test/packages.sh test
suite "lint rules" tools/lint/test.sh
suite "python harness" python3 test/python_test_runner.py --jobs "$ALBEDO_TEST_HARNESS_JOBS" test/harness/*_test.py
suite "go test" go -C cli test ./internal/... ./cmd/...
suite "API contract" go -C cli/tools/apigen test .
# Each wire format two languages share, both directions, batched through one
# peer process per side (test/contract/run.py). It loads the snapshot's beams.
suite "contracts" python3 test/contract/run.py
if [[ $(uname -s) == Linux ]]; then
  suite "Photon HEIC" env PYTHONPATH=test "$ALBEDO_PHOTON_TEST_PYTHON" tools/photon/test/normalize_heic_test.py
fi
suite "Photon bridge" node --test tools/photon/test/*.test.mjs
suite "web client" node --test web/scripts/*.test.mjs
# the Go e2e suite builds its own CLI and boots a hermetic daemon, so it must
# never reuse a cached run. Bound parallel scenarios while the other suites run.
go_parallel="$ALBEDO_TEST_GO_JOBS"
if $full; then
  # The hosted VM cannot hold the unit suites, TypeScript compiler, and
  # both end-to-end harnesses at once. Each harness still uses its lane plan.
  settle
  suite "web check" npm --prefix web run check
  settle
  suite "go e2e" go -C cli test -count=1 -parallel="$go_parallel" ./test/e2e
  settle
  suite "python e2e" python3 e2e/run.py
else
  if changed cli/; then
    suite "go e2e" go -C cli test -count=1 -parallel="$go_parallel" ./test/e2e
  fi
  if changed web/; then
    suite "web check" npm --prefix web run check
  fi
  mapfile -t selected < <(python3 e2e/e2e_select.py --print-reasons)
  suite "python e2e" python3 e2e/run.py "${selected[@]}"
fi
settle
# Kernels a suite detached get their grace period to leave; anything from this
# gate's snapshot still running after that was leaked by a scenario.
if ! test/reap-daemons.sh "$scratch" "$((ALBEDO_KERNEL_GRACE_SECONDS + 10))"; then
  failed=1
  echo "FAILED  leaked test processes"
fi
exit "$failed"
