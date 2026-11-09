# Exercise only Albedo's generated entries, not a live home-manager activation.
source "$homeManagerHelper"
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
