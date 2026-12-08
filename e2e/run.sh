#!/usr/bin/env bash
# Run Python e2e scenarios under pytest-xdist, one private daemon per scenario.
#
#   e2e/run.sh [pytest node id or path ...] [pytest option ...]
#
# With no paths it runs every scenario, in e2e/ and in extensions/*/e2e/. Each
# xdist worker runs one scenario at a time; ALBEDO_TEST_E2E_JOBS (from
# test/resources.sh) sets how many. Concurrent runs on one machine take turns,
# since they compete for the same daemons and kernels. pytest records each
# scenario's duration in $ALBEDO_TEST_TMP/e2e.xml, which e2e/e2e_select.py
# reads to keep the local gate within its budget.
set -euo pipefail
cd "$(dirname "$0")/.."
source test/resources.sh
root="${ALBEDO_TEST_TMP:-/tmp/albedo-tests}"
mkdir -p "$root"
paths=()
for argument in "$@"; do
  [[ $argument == -* ]] || paths+=("$argument")
done
if ((${#paths[@]} == 0)); then
  set -- "$@" e2e extensions/*/e2e
fi
exec flock "$root/e2e.lock" python3 -m pytest -n "$ALBEDO_TEST_E2E_JOBS" \
  --dist worksteal --durations 10 --junitxml "$root/e2e.xml" "$@"
