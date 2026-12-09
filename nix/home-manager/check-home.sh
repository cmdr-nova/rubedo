# shellcheck shell=bash
# shellcheck disable=SC1091
# Exercise only Albedo's generated entries, not a live home-manager activation.
# The test derivation supplies $homeManagerHelper and generates ./preflight,
# ./entry, ./settings-preflight, and ./settings-entry at check time.
# shellcheck source=/dev/null
source "${homeManagerHelper:?}"
source ./preflight
(
  export DRY_RUN=1
  source ./entry
)
test ! -e "$TMPDIR/private/.albedo"
source ./entry
test "$(stat -c %a "$TMPDIR/private/.albedo")" = 700

chmod 750 "$TMPDIR/private/.albedo"
touch "$TMPDIR/private/.albedo/keep"
source ./entry
test -f "$TMPDIR/private/.albedo/keep"
test "$(stat -c %a "$TMPDIR/private/.albedo")" = 750

rm -r "$TMPDIR/private/.albedo"
touch "$TMPDIR/private/.albedo"
if (source ./preflight); then
  echo 'Accepted occupied home' >&2
  exit 1
fi
if (source ./entry); then
  echo 'Created occupied home' >&2
  exit 1
fi
test -f "$TMPDIR/private/.albedo"

rm "$TMPDIR/private/.albedo"
ln -s "$TMPDIR/missing" "$TMPDIR/private/.albedo"
if (source ./preflight); then
  echo 'Accepted dangling home' >&2
  exit 1
fi
if (source ./entry); then
  echo 'Created dangling home' >&2
  exit 1
fi
test -L "$TMPDIR/private/.albedo"

# Run the generated merge with activation's errexit, including expected failures.
merge_settings() {
  bash -e -c 'source "$homeManagerHelper"; source ./settings-entry'
}
rm "$TMPDIR/private/.albedo"
source ./entry
settings_home="$TMPDIR/private/.albedo"
source ./settings-preflight
DRY_RUN=1 merge_settings
test -z "$(find "$settings_home" -mindepth 1)"
merge_settings
for document in capabilities config extensions picker; do
  test "$(stat -c %a "$settings_home/$document.json")" = 600
done
jq -e '.global.skills.example == false' "$settings_home/capabilities.json"
jq -e '.subagents.maxOpenChildren == 8' "$settings_home/extensions.json"
jq -e '.thinking == true' "$settings_home/picker.json"

cat >"$settings_home/config.json" <<'JSON'
{
  "active": "interactive",
  "providers": {
    "local": {"model": "old", "keep": true}
  },
  "models": ["old", "extra"],
  "keep": 1
}
JSON
chmod 640 "$settings_home/config.json"
merge_settings
jq -e '
  .active == "local"
  and .providers.local == {"model": "declared", "keep": true}
  and .models == ["declared"]
  and .keep == 1
' "$settings_home/config.json"
jq '.providers.local.model = "edited" | .keep = 2' "$settings_home/config.json" >edited
cat edited >"$settings_home/config.json"
merge_settings
jq -e '
  .providers.local.model == "declared"
  and .keep == 2
' "$settings_home/config.json"
test "$(stat -c %a "$settings_home/config.json")" = 640

cp -r "$settings_home" before-journal
for journal_kind in file symlink; do
  if [[ $journal_kind == file ]]; then
    printf '%s\n' 'leave unread' >"$settings_home/.settings-recovery"
    chmod 000 "$settings_home/.settings-recovery"
  else
    ln -s "$TMPDIR/absent-journal" "$settings_home/.settings-recovery"
  fi
  if (source ./settings-preflight); then
    echo 'Accepted pending recovery' >&2
    exit 1
  fi
  test -e "$settings_home/.settings-recovery" || test -L "$settings_home/.settings-recovery"
  rm "$settings_home/.settings-recovery"
  diff -r before-journal "$settings_home"
done

rm "$settings_home/"*.json
printf '%s\n' '{"broken":' >"$settings_home/extensions.json"
cp "$settings_home/extensions.json" malformed
if merge_settings; then
  echo 'Accepted malformed settings' >&2
  exit 1
fi
cmp malformed "$settings_home/extensions.json"
jq -e '.global.skills.example == false' "$settings_home/capabilities.json"
jq -e '.active == "local"' "$settings_home/config.json"
test ! -e "$settings_home/picker.json"

# Imported MCP servers merge like other declarations. A server saved through
# Albedo and a server the user switched off keep their stored keys.
rm "$settings_home/"*.json
cat >"$settings_home/extensions.json" <<'JSON'
{
  "mcp": {
    "servers": {
      "saved": {"type": "http", "url": "https://saved.example/mcp"},
      "context7": {"type": "http", "url": "https://old.example/mcp", "enabled": false}
    }
  }
}
JSON
bash -e -c 'source "$homeManagerHelper"; source ./mcp-settings-entry'
jq -e '
  .enabled.mcp == true
  and .mcp.servers.context7 == {
    "type": "http",
    "url": "https://mcp.context7.com/mcp",
    "headers": {"CONTEXT7_API_KEY": {"env": "CONTEXT7_API_KEY"}, "X-Client": "albedo"},
    "enabled": false
  }
  and .mcp.servers.saved == {"type": "http", "url": "https://saved.example/mcp"}
  and .mcp.servers.everything == {
    "type": "stdio",
    "command": "npx",
    "args": ["-y", "@modelcontextprotocol/server-everything"],
    "env": {"LOG_LEVEL": "debug"},
    "callTimeoutMs": 30000
  }
  # The Authorization header named a variable, so Albedo reads the variable
  # rather than sending the header, and keeps the headers it can send as written.
  and .mcp.servers.token == {
    "type": "http",
    "url": "https://mcp.example.com/mcp",
    "headers": {"X-Client": "albedo"},
    "bearerTokenEnvVar": "MCP_TOKEN"
  }
  and .mcp.servers.codeberg.type == "stdio"
  and (.mcp.servers.codeberg.command | startswith("/"))
  and (.mcp.servers.codeberg | has("args") or has("env") | not)
' "$settings_home/extensions.json"

# Check replacement in the generated declaration without saved transport keys.
rm "$settings_home/extensions.json"
bash -e -c 'source "$homeManagerHelper"; source ./mcp-override-entry'
jq -e '
  .enabled.mcp == false
  and .mcp.servers.context7 == {
    "type": "stdio",
    "command": "replacement",
    "env": {"TOKEN": {"env": "REPLACEMENT_TOKEN"}}
  }
  and .mcp.servers.everything.command == "npx"
' "$settings_home/extensions.json"
