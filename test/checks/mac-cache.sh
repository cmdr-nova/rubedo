#!/usr/bin/env bash
# Exercise the literal CI steps against a disposable store, using only test keys.
set -euo pipefail
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)
export RUNNER_TEMP="$tmp" GITHUB_OUTPUT="$tmp/output" XDG_CACHE_HOME="$tmp/xdg"
export NIX_REMOTE="$tmp/store" NIX_CONFIG='experimental-features = nix-command'
step() {
  awk -v name="$1" '
    $0 == "      - name: " name {found=1; next}
    found && /^        run: [|]$/ {body=1; next}
    body && /^      - / {exit}
    body {print substr($0,11)}
    END {if (!body) exit 1}
  ' .github/workflows/ci.yml >"$tmp/step"
  bash -eo pipefail "$tmp/step"
}
reject() {
  if "$@" >"$tmp/rejection" 2>&1; then
    echo "unexpected success for $1" >&2
    exit 1
  fi
}
mkdir "$tmp/rubedo-artifact"
echo fixture >"$tmp/albedo-1.0.0"
OUT=$(nix store add-file "$tmp/albedo-1.0.0")
export OUT GITHUB_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=1
echo "$OUT" >"$tmp/rubedo-artifact/store-path"
echo "$OUT" >"$tmp/rubedo-artifact/closure.paths"
step 'Stage Mac cache'
INDEX=$(sed -n 's/^index=//p' "$GITHUB_OUTPUT")
export INDEX DATA_ID=3 DATA_DIGEST=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
CACHE_KEY=$(nix key generate-secret --key-name rubedo-mac-1)
PUBLIC_KEY=$(nix key convert-secret-to-public <<<"$CACHE_KEY")
export PUBLIC_KEY
INDEX=broken reject step 'Validate Mac cache metadata'
GITHUB_RUN_ATTEMPT=2 reject step 'Validate Mac cache metadata'
DATA_ID=0 reject step 'Validate Mac cache metadata'
bad_graph=$(
  python3 - <<'PY'
import base64, json, os, zlib
*identity, rows = json.loads(zlib.decompress(base64.b64decode(os.environ["INDEX"])))
rows[0][-1] = "0" * 32 + "-missing"
print(base64.b64encode(zlib.compress(json.dumps([*identity, rows]).encode())).decode())
PY
)
INDEX="$bad_graph" reject step 'Validate Mac cache metadata'
step 'Validate Mac cache metadata'
other=$(nix key generate-secret --key-name rubedo-mac-1)
CACHE_KEY="$other" reject step 'Sign Mac cache metadata'
CACHE_KEY='' reject step 'Sign Mac cache metadata'
export CACHE_KEY
step 'Sign Mac cache metadata'
unset CACHE_KEY
ssh-keygen -q -t ed25519 -N '' -f "$tmp/fixture"
SIGNING_KEY=$(cat "$tmp/fixture")
export SIGNING_KEY CACHE_ENABLED=1 MAC_ID=2 LINUX_ID=1 RUN_ID=123 ATTEMPT=1
export SOURCE=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa REPOSITORY=cmdr-nova/rubedo
export LINUX_DIGEST="$DATA_DIGEST" MAC_DIGEST="$DATA_DIGEST"
mkdir "$tmp/disabled"
RUNNER_TEMP="$tmp/disabled" CACHE_ENABLED=0 step 'Sign manifest after every required CI job succeeds'
test -f "$tmp/disabled/release-manifest/release.json.sig"
test ! -e "$tmp/disabled/mac-index"
SIGNING_KEY='' reject step 'Sign manifest after every required CI job succeeds'
step 'Sign manifest after every required CI job succeeds'
unset SIGNING_KEY
cd "$tmp/mac-index"
printf 'daemon-release %s\n' "$(cat "$tmp/fixture.pub")" >signers
ssh-keygen -Y verify -f signers -I daemon-release -n daemon-release-macos-cache-v1 -s cache.json.sig <cache.json
sha256sum -c SHA256SUMS
python3 - <<'PY'
import hashlib, json, os
from pathlib import Path
binding = json.loads(Path("cache.json").read_bytes())
assert binding == {
    "v": 1, "artifact_id": 3, "sha256": os.environ["DATA_DIGEST"], "key": os.environ["PUBLIC_KEY"],
    "manifest_sha256": hashlib.sha256(Path("../release-manifest/release.json").read_bytes()).hexdigest(),
    "cache_index_sha256": hashlib.sha256(Path("SHA256SUMS").read_bytes()).hexdigest(),
}
PY
mv ../mac-cache-data/nar cache/
grep -q '^Sig: rubedo-mac-1:' cache/*.narinfo
verify() {
  nix store verify --store "file://$tmp/mac-index/cache" --recursive --sigs-needed 1 \
    --trusted-public-keys "$PUBLIC_KEY" "$OUT"
}
verify
wrong=$(nix key generate-secret --key-name rubedo-mac-1 | nix key convert-secret-to-public)
PUBLIC_KEY="$wrong" reject verify
for info in cache/*.narinfo; do
  cp "$info" "$tmp/original"
  sed '/^Sig:/d' "$tmp/original" >"$info"
  reject verify
  mv "$tmp/original" "$info"
done
for nar in cache/nar/*.nar.zst; do
  printf 'damaged' >"$nar"
done
reject verify
