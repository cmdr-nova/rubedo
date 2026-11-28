# Select the bundled calls from the canonical registry in their declared order.
BEGIN {
  split(packages, names, " ")
  for (i in names) installed[names[i]] = 1
}
/\/\/ nix:begin / {
  for (i = 3; i <= NF; i++)
    if (!("albedo_ext_" $i in installed)) skip = 1
  next
}
/\/\/ nix:otherwise / {
  if (skip) {
    sub(/\/\/ nix:otherwise /, "")
    print
  }
  next
}
/\/\/ nix:end/ { skip = 0; next }
skip { next }
/^import albedo_ext_/ { if (!($2 in installed)) next }
/^[[:space:]]*albedo_ext_[a-z_0-9]+\./ {
  name = $0
  sub(/^[[:space:]]*/, "", name)
  sub(/\..*/, "", name)
  if (!(name in installed)) next
}
{ print }
