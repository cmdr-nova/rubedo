# Exercise only Albedo's generated entries, not a live Home Manager activation.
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
