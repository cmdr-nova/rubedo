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
#
# systemctl show prints ExecStart as text that does not quote its fields, so
# a path containing " ; argv[]=" reads as another program. The hook reads the
# property as JSON through busctl instead, which needs systemd 240 or later
# and the user's session bus. A manager without either is skipped.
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

# loaded_program prints the program of the one command in a unit's loaded
# ExecStart, given the property as busctl --json=short prints it, and nothing
# for any other number of commands. It reads the JSON with string escapes in
# mind, so no text inside an argument is taken for structure. A path with an
# escape in it is not one of this package's and prints nothing.
loaded_program() {
  case $1 in
  '{"type":"a(sasbttttuii)","data":['*) ;;
  *) return 0 ;;
  esac
  printf '%s\n' "$1" | awk '
    { text = text $0 }
    END {
      depth = 0; quoted = 0; escaped = 0; commands = 0; found = 0
      for (i = 1; i <= length(text); i++) {
        c = substr(text, i, 1)
        if (quoted) {
          if (escaped) { escaped = 0; word = word c; plain = 0 }
          else if (c == "\\") { escaped = 1; plain = 0 }
          else if (c == "\"") {
            quoted = 0
            if (depth == 2 && commands == 1 && !found) { program = word; clean = plain; found = 1 }
          }
          else word = word c
          continue
        }
        if (c == "\"") { quoted = 1; word = ""; plain = 1 }
        else if (c == "[") { depth++; if (depth == 2) commands++ }
        else if (c == "]") depth--
      }
      if (commands == 1 && found && clean) print program
    }'
}

for runtime in "$runtime_root"/[0-9]*; do
  # systemctl --user reaches the user manager through its private socket when
  # there is no session bus, but busctl needs the bus.
  [ -S "$runtime/bus" ] || continue
  uid=${runtime##*/}
  user=$(id -nu "$uid" 2>/dev/null) || continue
  as_user() {
    # shellcheck disable=SC2086 # $limit is a command prefix or nothing
    $limit runuser -u "$user" -- env XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" "$@"
  }
  units=$(as_user systemctl --user list-units --state=active --plain --no-legend 'albedo-web.service' 'systems.albedo.web-*.service' 2>/dev/null) || continue
  printf '%s\n' "$units" | while read -r unit _; do
    case $unit in
    albedo-web.service | systems.albedo.web-*.service) ;;
    *) continue ;;
    esac
    # The loaded definition is what a restart runs, even when the file on
    # disk changed since.
    object=$(as_user busctl --user --json=short call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager GetUnit s "$unit" 2>/dev/null) || continue
    object=$(printf '%s\n' "$object" | sed -n 's|^{"type":"o","data":\["\(/[A-Za-z0-9_/]*\)"\]}$|\1|p')
    [ -n "$object" ] || continue
    starts=$(as_user busctl --user --json=short get-property org.freedesktop.systemd1 "$object" org.freedesktop.systemd1.Service ExecStart 2>/dev/null) || continue
    program=$(loaded_program "$starts")
    [ -n "$program" ] || continue
    packaged "$program" || continue
    as_user systemctl --user try-restart -- "$unit" >/dev/null 2>&1 || true
  done
done
exit 0
