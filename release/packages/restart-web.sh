#!/bin/sh
# Runs as root after the deb, rpm or Arch package is installed or upgraded.
# A running web gateway keeps its old albedo-web binary but reads the new web
# files from disk, and the new page does not work with the old binary. For
# each user service manager, restart the active gateway units whose loaded
# definition starts this package: albedo-web.service or
# systems.albedo.web-<hash>.service. A unit that starts another program, such
# as a Home Manager unit that runs its own Nix store path or a unit from
# another installation, belongs to whoever wrote it and is left alone, as is a
# unit whose program cannot be read. A gateway started by a plain `albedo web`
# is replaced the next time albedo web runs. Nothing here may fail the package
# transaction.
command -v systemctl >/dev/null 2>&1 || exit 0
command -v runuser >/dev/null 2>&1 || exit 0
limit=
if command -v timeout >/dev/null 2>&1; then limit="timeout 30"; fi
# Tests point this at their own runtime directories.
runtime_root=${ALBEDO_USER_RUNTIME_ROOT:-/run/user}

# packaged reports whether an executable belongs to this package: the
# launchers in /usr/bin, or the binaries under /usr/lib/albedo/bin that a unit
# from `albedo web install` names (release/packages/nfpm.yaml).
packaged() {
  resolved=$(readlink -f -- "$1" 2>/dev/null) || resolved=$1
  case $resolved in
  /usr/bin/albedo | /usr/bin/albedo-web | /usr/lib/albedo/bin/albedo | /usr/lib/albedo/bin/albedo-web) return 0 ;;
  esac
  return 1
}

for runtime in "$runtime_root"/[0-9]*; do
  # systemctl --user reaches the user manager through its private socket when
  # there is no session bus, so either one means a manager is running.
  [ -S "$runtime/bus" ] || [ -S "$runtime/systemd/private" ] || continue
  uid=${runtime##*/}
  user=$(id -nu "$uid" 2>/dev/null) || continue
  bus=
  if [ -S "$runtime/bus" ]; then bus="DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus"; fi
  manager() {
    # shellcheck disable=SC2086 # $limit is a command prefix or nothing, $bus an assignment or nothing
    $limit runuser -u "$user" -- env XDG_RUNTIME_DIR="$runtime" $bus systemctl --user "$@"
  }
  units=$(manager list-units --state=active --plain --no-legend 'albedo-web.service' 'systems.albedo.web-*.service' 2>/dev/null) || continue
  printf '%s\n' "$units" | while read -r unit _; do
    case $unit in
    albedo-web.service | systems.albedo.web-*.service) ;;
    *) continue ;;
    esac
    # The loaded definition is what a restart runs, even when the file on
    # disk changed since.
    starts=$(manager show --property=ExecStart --value -- "$unit" 2>/dev/null) || continue
    case $starts in
    *path=*path=*) continue ;; # more than one program
    *"{ path="*) ;;
    *) continue ;;
    esac
    program=${starts#*"{ path="}
    program=${program%%" ;"*}
    packaged "$program" || continue
    manager try-restart -- "$unit" >/dev/null 2>&1 || true
  done
done
exit 0
