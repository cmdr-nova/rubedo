#!/usr/bin/env bash
# Stop every process still running code from a test daemon snapshot under $1,
# and exit 1 if there was one. $2 is how many seconds to wait first for them to
# leave on their own (default 0).
#
# A test daemon stops when the suite that started it exits, through
# ALBEDO_PARENT_PID. A daemon that a scenario starts as a service drops that
# variable by design, so it outlives a suite that dies before its cleanup runs.
# Such a daemon, and its kernels, name the snapshot directory in their command
# lines, which is how this finds them.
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

running() {
  local pid
  for pid in $(pgrep -f -- "$pattern" || true); do
    if [[ $ancestors != *" $pid "* && $pid != "$BASHPID" ]]; then
      echo "$pid"
    fi
  done
}

for ((waited = 0; waited < wait_seconds; waited++)); do
  if [[ -z "$(running)" ]]; then
    exit 0
  fi
  sleep 1
done

mapfile -t leaked < <(running)
if ((${#leaked[@]} == 0)); then
  exit 0
fi
echo "processes outlived their test run under $under:" >&2
for pid in "${leaked[@]}"; do
  # The home names the scenario that started a leaked daemon.
  home="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | sed -n 's/^ALBEDO_HOME=//p')"
  echo "  $pid ${home:-$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-160)}" >&2
done
kill "${leaked[@]}" 2>/dev/null
for ((waited = 0; waited < 5; waited++)); do
  if [[ -z "$(running)" ]]; then
    exit 1
  fi
  sleep 1
done
mapfile -t stubborn < <(running)
if ((${#stubborn[@]} > 0)); then
  kill -9 "${stubborn[@]}" 2>/dev/null
fi
exit 1
