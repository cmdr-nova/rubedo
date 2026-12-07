#!/usr/bin/env bash
# Run from the Nix development shell. Uses a real daemon and the public relay.
# Runs probe.mjs, or the probe named as the first argument, such as qr.mjs.
set -euo pipefail
cd "$(dirname "$0")/../../.."
: "${ALBEDO_CLI:?Path to the built albedo CLI}"
: "${ALBEDO_DAEMON:?Path to the private snapshot launcher}"
: "${ALBEDO_IROH_BIN:?Path to the built native iroh companion}"
export ALBEDO_WEB_DIST="${ALBEDO_WEB_DIST:-$PWD/web/dist}"
# The probe serves this build as a static site, without the gateway's marker.
export SITE_DIST="${SITE_DIST:-$ALBEDO_WEB_DIST}"
export CHROME="${CHROME:-$(command -v chrome-headless-shell)}"
export ALBEDO_PAIRING_EVIDENCE="${ALBEDO_PAIRING_EVIDENCE:-$(mktemp -d)}"
ALBEDO_HOME="$(mktemp -d)"
export ALBEDO_HOME
export ALBEDO_PARENT_PID=$$ ALBEDO_STANDBY=0 ALBEDO_NO_BROWSER=1
gateway=''
probe=''

# Processes started with this run's ALBEDO_HOME: the daemon, its companion,
# the gateway, the probe, and its browsers. Other daemons are left alone.
own_processes() {
  local pid
  for pid in $(pgrep -u "$UID" || true); do
    [[ $pid == "$$" ]] && continue
    if { tr '\0' '\n' <"/proc/$pid/environ" ||
      ps eww -o command= -p "$pid" | tr ' ' '\n'; } 2>/dev/null |
      grep -qxF "ALBEDO_HOME=$ALBEDO_HOME"; then
      printf '%s\n' "$pid"
    fi
  done
}

cleanup() {
  local status=$? pid
  local -a left=()
  trap - EXIT INT TERM
  for pid in $probe $gateway; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  "$ALBEDO_CLI" daemon --stop >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do
    mapfile -t left < <(own_processes)
    ((${#left[@]} == 0)) && break
    sleep .1
  done
  if ((${#left[@]} > 0)); then
    printf 'Stopping leftover probe processes: %s\n' "${left[*]}" >&2
    kill "${left[@]}" 2>/dev/null || true
    sleep 1
    mapfile -t left < <(own_processes)
    ((${#left[@]} > 0)) && kill -9 "${left[@]}" 2>/dev/null || true
  fi
  rm -rf -- "$ALBEDO_HOME"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
umask 077
mkdir -p "$ALBEDO_PAIRING_EVIDENCE"
# The first invitation measures the public relays for real. Later resets
# measure through this stand-in, which answers with the relay the probe writes
# to ALBEDO_PAIRING_NEAREST, so the probe can tell a new measurement from a
# restored choice. Everything else goes to the real helper.
export ALBEDO_PAIRING_NEAREST="$ALBEDO_HOME/nearest"
helper=$ALBEDO_IROH_BIN
export ALBEDO_IROH_BIN="$ALBEDO_HOME/albedo-iroh"
cat >"$ALBEDO_IROH_BIN" <<STAND_IN
#!/bin/sh
if [ "\$1" = nearest ] && [ -s '$ALBEDO_PAIRING_NEAREST' ]; then
  exec cat '$ALBEDO_PAIRING_NEAREST'
fi
exec '$helper' "\$@"
STAND_IN
chmod 700 "$ALBEDO_IROH_BIN"
"$ALBEDO_CLI" web --local --foreground --bind-url http://127.0.0.1:0 --no-auth=false --no-open >"$ALBEDO_HOME/gateway.log" 2>&1 &
gateway=$!
ADMIN=
# A first daemon start under a loaded machine can take most of a minute.
for _ in $(seq 1 300); do
  ADMIN=$(sed -nE 's/.*(http:\/\/127\.0\.0\.1:[0-9]+\/\?key=[0-9a-f]+).*/\1/p' "$ALBEDO_HOME/gateway.log" | head -1)
  [[ -n $ADMIN ]] && break
  if ! kill -0 "$gateway" 2>/dev/null; then
    cat "$ALBEDO_HOME/gateway.log" >&2
    exit 1
  fi
  sleep .2
done
if [[ -z $ADMIN ]]; then
  printf 'The gateway printed no sign-in link:\n' >&2
  cat "$ALBEDO_HOME/gateway.log" >&2
  exit 1
fi
export ADMIN
started=$SECONDS
# In the background, so a signal reaches the trap without waiting for it.
node "${1:-test/manual/iroh-pairing/probe.mjs}" &
probe=$!
wait "$probe"
printf 'Probe passed in %ss. Browser screenshots in %s\n' \
  "$((SECONDS - started))" "$ALBEDO_PAIRING_EVIDENCE"
