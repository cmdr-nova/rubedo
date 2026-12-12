# Select the bundled calls from the canonical registry in their declared order.
BEGIN {
  split(packages, names, " ")
  for (i in names) installed[names[i]] = 1
}
/^import albedo_ext_/ { if (!($2 in installed)) next }
/^[[:space:]]*albedo_ext_[a-z_0-9]+\./ {
  name = $0
  sub(/^[[:space:]]*/, "", name)
  sub(/\..*/, "", name)
  if (!(name in installed)) next
}
{ print }
