#!/usr/bin/env bash
# Compile the daemon and copy its code into $1 beside a launcher, then print the
# launcher's path for ALBEDO_DAEMON. Test daemons boot from the copy instead of
# `gleam run`: none of them takes the build lock, so they boot side by side and
# beside a running `gleam test`, and a rebuild during the run cannot change the
# code under a daemon that is still loading modules.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$1"
# A git dependency fetch must not walk up into the checkout's shared .git (see
# nix/devShells.nix).
export GIT_CEILING_DIRECTORIES="$root/apps/albedo/build${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
# A reused directory would keep the previous beams, and `ln -s` would follow its
# old priv link into the checkout.
rm -rf "$out"
# The checkout's build step also rebuilds albedo's application when it holds a
# stale copy of a module that moved into a workspace package.
"$root/apps/albedo/priv/bin/albedo-build"
mkdir -p "$out"
for ebin in "$root"/apps/albedo/build/dev/erlang/*/ebin; do
  package="$(dirname "$ebin")"
  name="$(basename "$package")"
  mkdir -p "$out/$name"
  cp -R "$ebin" "$out/$name/ebin"
  # A sealed snapshot owns its priv tree too; later source edits cannot change it.
  if [ -d "$package/priv" ]; then
    cp -RL "$package/priv" "$out/$name/priv"
  fi
done
# Python caches are build artifacts, not changes to a sealed snapshot.
python3 -m compileall -q -f --invalidation-mode checked-hash "$out/albedo/priv/python"
ALBEDO_BUILD_APP="$out/albedo" "$root/apps/albedo/priv/bin/albedo-daemon" erl -pa "$out"/*/ebin -noshell -eval 'application:ensure_all_started(crypto), {ok, nil} = albedo@lifecycle@build_identity:seal_build(unicode:characters_to_binary(os:getenv("ALBEDO_BUILD_APP"))), halt().'
cat >"$out/albedo-daemon" <<EOF
#!/bin/sh
exec "$root/apps/albedo/priv/bin/albedo-daemon" erl -pa "$out"/*/ebin -eval 'albedo@@main:run(albedo)' -noshell -extra "\$@"
EOF
chmod +x "$out/albedo-daemon"
echo "$out/albedo-daemon"
