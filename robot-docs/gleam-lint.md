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
[process-wide registrations](#process-wide-registration-checks), and
[extension table ownership](../tools/lint/src/albedo_lint/rules/table_ownership.gleam).
Their configured severities and built-in rules are in `gleam.toml`. See
[test execution](testing.md) for the full gate.

## Extension boundary review

Run `nix develop -c test/gleam-lint.sh --review` to inspect extension boundary
diagnostics. The review profile is a standalone TOML file copied into a scratch
project, with `src` and `test` linked to the checkout. It does not inherit root
profile settings.

The six rules are `albedo_extension_daemon_import`,
`albedo_extension_harness_import`, `albedo_extension_external`,
`albedo_extension_cross_import`, `albedo_core_extension_import`, and
`albedo_sdk_daemon_import`. The first four check daemon imports, host harness
imports, non-owned Erlang bindings, and imports across extensions respectively.
The fifth checks imports of extension modules, and bindings to extension-owned
Erlang modules, from core and SDK modules. The sixth checks daemon imports and
bindings to daemon Erlang modules from SDK modules. The
[SDK import contract](extensions.md#sdk-imports-and-native-bindings) owns the
allow-lists and replacement guidance. All six are errors in the default and
review profiles. Cross-extension imports are permitted only through the explicit
public feature modules listed in that contract.

`albedo_core_extension_import` exempts only the extension registry. It has no
baseline. Fix a new finding with a plugin contract or a core module instead of
an exemption.

The [lint index](../tools/lint/src/albedo_lint/index.gleam) records extension
ownership of Erlang modules, the Erlang modules that live in the daemon, Gleam
source paths, and table ownership. Rule tests parse source fixtures and run the
real visitors without a daemon. Run them with
`nix develop -c tools/lint/test.sh`.

The boundary index retains every path with identical source text. A copied test
file cannot hide an extension violation. When multiple extensions share the same
source, the rules check each owner and deduplicate equivalent diagnostics.

## Process-wide registration checks

Two checks enforce the
[process-wide registration rule](extensions.md#sdk-imports-and-native-bindings)
for files under `src/albedo/harness/sdk` and `src/albedo/harness/extensions`.
Both read one [allow-list](../tools/lint/src/albedo_lint/registrations.gleam),
which also defines the facilities they match.

The
[`albedo_process_registration`](../tools/lint/src/albedo_lint/rules/process_registration.gleam)
rule reads Gleam modules. It flags `@external(erlang, M, F)` bindings to
`erlang` `register`, `unregister`, `whereis`, and `registered`, any `global`,
`persistent_term`, or `albedo_registry` function, `ets:new`, and `application`
`get_env`, `set_env`, and `unset_env`. It also flags bindings to the OTP starts
that accept a name: `start`, `start_link`, and `start_monitor` in `gen_server`,
`gen_statem`, and `gen_event`, and `start_link` in `supervisor` and
`supervisor_bridge`. A binding cannot show its arguments, so every `ets:new` and
OTP start binding counts. The rule also flags `register`, `unregister`, `named`,
and `named_subject` from `gleam/erlang/process`, `named` from `gleam/otp/actor`,
and `named` and `get_by_name` from `gleam/otp/factory_supervisor`. It resolves
import aliases and unqualified imports. It is an error in the default and review
profiles.

The
[Erlang registration check](../tools/lint/src/albedo_lint/erlang_registrations.gleam)
reads `.erl` and `.hrl` files.
`albedo-lint --erlang-registrations --project DIR` runs it, and
[test/gleam-lint.sh](../test/gleam-lint.sh) runs it against the checkout before
glinter in every profile. It is a text scan. It blanks comments, strings, and
character literals, and reads a quoted atom such as `'global'` as its name. It
then matches the same `M:F` calls, bare `register(`, `unregister(`, and
`whereis(` calls, and bare `registered()`. `ets:new` counts only when
`named_table` appears in its argument list. An OTP start counts only when its
first argument is a `{local, _}`, `{global, _}`, or `{via, _, _}` name, so a
supervisor child-spec id is not a registration. A process started through
`proc_lib` registers itself with `register`, which the check matches.
`apply(M, F, Args)`, `erlang:apply(M, F, Args)`, and an `{M, F, [Args]}` tuple
such as a child spec's start count as the call they name when `M` and `F` are
literal atoms. A macro or variable that hides the module, the function, the
name, or the option is not matched. The check also fails on an `.erl` or `.hrl`
allow-list entry that matches no call, so delete an entry with the use it
covered.

Each allow-list entry names a file, a target, a reason, and a short note. A
target is `module:function` for Erlang and `gleam/module.function` for Gleam
APIs. Use the reasons `Cache`, `SingleFlight`, `Subscriptions`, `Lock`, or
`HandleName`. `HandleName` covers a fresh name from `process.new_name` that an
opaque handle holds, so a supervised process keeps the same address across
restarts. The handle is the application interface, not enforced isolation. The
actor still registers the name, so any Erlang code can find the process in
`registered()`. Do not allow a registered name, registry key, or persistent term
that finds a process, handler, or callback carrying behavior. Do not find a
process by enumerating registered names. Pass a capability or opaque handle in a
context instead. Test probes under `test/` are outside these checks and may
enumerate names to inspect a running daemon. The rule tests in
[process_registration_test.gleam](../tools/lint/test/process_registration_test.gleam)
run both checks on fixtures.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
