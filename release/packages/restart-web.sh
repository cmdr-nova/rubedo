#!/bin/sh
# Runs as root after the deb, rpm or Arch package is installed or upgraded.
# A running web gateway keeps its old albedo-web binary but reads the new web
# files from disk, and the new page does not work with the old binary. Restart
# every gateway a user service manager runs: albedo-web.service (Home Manager)
# and systems.albedo.web-<hash>.service (albedo web install). try-restart
# leaves stopped units stopped. A gateway started by a plain `albedo web` is
# replaced the next time albedo web runs. Nothing here may fail the package
# transaction.
command -v systemctl >/dev/null 2>&1 || exit 0
command -v runuser >/dev/null 2>&1 || exit 0
limit=
if command -v timeout >/dev/null 2>&1; then limit="timeout 30"; fi
for runtime in /run/user/[0-9]*; do
  # systemctl --user reaches the user manager through its private socket when
  # there is no session bus, so either one means a manager is running.
  [ -S "$runtime/bus" ] || [ -S "$runtime/systemd/private" ] || continue
  uid=${runtime##*/}
  user=$(id -nu "$uid" 2>/dev/null) || continue
  bus=
  if [ -S "$runtime/bus" ]; then bus="DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus"; fi
  # One unit per call: a name the manager does not know fails only its call.
  for unit in albedo-web.service 'systems.albedo.web-*.service'; do
    # shellcheck disable=SC2086 # $limit is a command prefix or nothing, $bus an assignment or nothing
    $limit runuser -u "$user" -- env XDG_RUNTIME_DIR="$runtime" $bus \
      systemctl --user try-restart "$unit" >/dev/null 2>&1 || true
  done
done
exit 0
