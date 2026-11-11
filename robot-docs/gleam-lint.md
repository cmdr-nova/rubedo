# Gleam lint

[test/gleam-lint.sh](../test/gleam-lint.sh) runs `albedo-lint`, the project's glinter wrapper. The default profile in [gleam.toml](../gleam.toml) includes `src/` and `test/` and promotes warnings to errors. [test/quick.sh](../test/quick.sh) runs it as part of the commit gate.

## Profiles

Run `nix develop -c test/gleam-lint.sh` for the default profile. `--review` and `--all` select the corresponding files in [test/manual](../test/manual), using a temporary project linked to the checkout. Those profiles are for inspection, not the default gate.

## Project rules

[albedo-lint](../tools/lint/src/albedo_lint.gleam) registers project rules in addition to glinter's rules. The rule implementations cover [clock access](../tools/lint/src/albedo_lint/rules/clock.gleam), [text scalar operations](../tools/lint/src/albedo_lint/rules/text_scalars.gleam), and [extension table ownership](../tools/lint/src/albedo_lint/rules/table_ownership.gleam). Their configured severities and built-in rules are in `gleam.toml`. See [test execution](testing.md) for the full gate.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
