#!/usr/bin/env bash
# Stop every process still running code from a test daemon snapshot under $1,
# and exit 1 if there was one. $2 is how many seconds to wait first for them to
# leave on their own (default 0).
#
# A test daemon stops when the suite that started it exits, through
# ALBEDO_PARENT_PID. A daemon that a scenario starts as a service drops that
# variable by design, so it outlives a suite that dies before its cleanup runs.
# Daemons and kernels execute code from the snapshot. A command line that
# only mentions a path under it is not sufficient to identify a workload.
#
# test.sh runs this for its own snapshot when the gate ends. Run it by hand on
# the scratch root to clear what an older or interrupted run left. That also
# stops the daemons of a gate that is still running, in any checkout:
#   test/reap-daemons.sh "${ALBEDO_TEST_TMP:-/tmp/albedo-tests}"
set -uo pipefail
under="${1:?usage: $0 <snapshot directory> [seconds to wait]}"
wait_seconds="${2:-0}"
# pgrep takes an extended regular expression; snapshot paths are literal.
pattern="$(printf '%s/' "${under%/}" | sed 's/[][\\.^$*+?(){}|]/\\&/g')"

# A shell or other caller can name the snapshot in its arguments. It owns
# this reaper, so exclude it and the rest of our process ancestry.
ancestors=" $$ "
parent="$PPID"
while [[ -n $parent && $parent != 0 ]]; do
  ancestors+="$parent "
  read -r parent < <(ps -o ppid= -p "$parent") || break
done

process_reader="$(dirname "$0")/snapshot_processes.py"
running() {
  local pid
  local -a candidates=()
  for pid in $(pgrep -f -- "$pattern" || true); do
    if [[ $ancestors != *" $pid "* && $pid != "$BASHPID" ]]; then
      candidates+=("$pid")
    fi
  done
  if ((${#candidates[@]} > 0)); then
    python3 "$process_reader" "$under" "${candidates[@]}"
  fi
}

for ((waited = 0; waited < wait_seconds; waited++)); do
  pending="$(running)" || exit 1
  if [[ -z $pending ]]; then
    exit 0
  fi
  sleep 1
done

pending="$(running)" || exit 1
if [[ -z $pending ]]; then
  exit 0
fi
mapfile -t leaked <<<"$pending"
echo "processes outlived their test run under $under:" >&2
for pid in "${leaked[@]}"; do
  # The home names the scenario that started a leaked daemon.
  home=""
  if [[ -r /proc/$pid/environ ]]; then
    home="$(tr '\0' '\n' 2>/dev/null <"/proc/$pid/environ" | sed -n 's/^ALBEDO_HOME=//p')"
  fi
  echo "  $pid ${home:-$(ps -ww -p "$pid" -o args= | cut -c1-160)}" >&2
done
kill "${leaked[@]}" 2>/dev/null
for ((waited = 0; waited < 5; waited++)); do
  pending="$(running)" || exit 1
  if [[ -z $pending ]]; then
    exit 1
  fi
  sleep 1
done
pending="$(running)" || exit 1
if [[ -n $pending ]]; then
  mapfile -t stubborn <<<"$pending"
  kill -9 "${stubborn[@]}" 2>/dev/null
fi
exit 1
