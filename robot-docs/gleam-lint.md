# Gleam lint

[test/gleam-lint.sh](../test/gleam-lint.sh) runs `albedo-lint`, the project's
glinter wrapper. The default profile in [gleam.toml](../gleam.toml) includes
`src/` and `test/` and promotes warnings to errors.
[test/quick.sh](../test/quick.sh) runs it as part of the commit gate.

## Profiles

Run `nix develop -c test/gleam-lint.sh` for the default profile. `--review` and
`--all` select the corresponding files in [test/manual](../test/manual), using a
temporary project linked to the checkout. Those profiles are for inspection, not
the default gate.

## Project rules

[albedo-lint](../tools/lint/src/albedo_lint.gleam) registers project rules in
addition to glinter's rules. The rule implementations cover
[clock access](../tools/lint/src/albedo_lint/rules/clock.gleam),
[text scalar operations](../tools/lint/src/albedo_lint/rules/text_scalars.gleam),
[core imports of extension modules](../tools/lint/src/albedo_lint/rules/core_extension_import.gleam),
and
[extension table ownership](../tools/lint/src/albedo_lint/rules/table_ownership.gleam).
Their configured severities and built-in rules are in `gleam.toml`. See
[test execution](testing.md) for the full gate.

## Extension boundary review

Run `nix develop -c test/gleam-lint.sh --review` to inspect extension boundary
diagnostics. The review profile is a standalone TOML file copied into a scratch
project, with `src` and `test` linked to the checkout. It does not inherit root
profile settings.

The five rules are `albedo_extension_daemon_import`,
`albedo_extension_harness_import`, `albedo_extension_external`,
`albedo_extension_cross_import`, and `albedo_core_extension_import`. The first
four check direct daemon imports, host harness imports, non-owned Erlang
bindings, and imports across extensions respectively. The fifth checks imports
of extension modules, and bindings to extension-owned Erlang modules, from core
and SDK modules. The
[SDK import contract](extensions.md#sdk-imports-and-native-bindings) owns the
allow-lists and replacement guidance. All five are errors in the default and
review profiles. Cross-extension imports are permitted only through the explicit
public feature modules listed in that contract.

`albedo_core_extension_import` exempts the extension registry and a baseline of
existing core imports. Each baseline entry pairs an importing file with one
imported module or bound native, so a new pair fails even when the file or
module already appears in the list. The baseline only shrinks. When a change
removes one of those imports, delete its entry in the same change. Do not add an
entry to silence the rule.

The [lint index](../tools/lint/src/albedo_lint/index.gleam) records extension
ownership of Erlang modules alongside Gleam source paths and table ownership.
Rule tests parse source fixtures and run the real visitors without a daemon. Run
them with `nix develop -c tools/lint/test.sh`.

The boundary index retains every path with identical source text. A copied test
file cannot hide an extension violation. When multiple extensions share the same
source, the rules check each owner and deduplicate equivalent diagnostics.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
