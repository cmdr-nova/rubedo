# albedo-lint

`albedo-lint` runs glinter with Albedo's import, capability, storage, process,
clock, and text rules. Its entrypoints and test scripts are:

- [`albedo_lint.main`](src/albedo_lint.gleam) registers project rules and
  accepts `--project` to locate the checkout.
- `--erlang-registrations` runs the
  [Erlang registration check](src/albedo_lint/erlang_registrations.gleam)
  instead of glinter.
- [`test/checks/gleam-lint.sh`](../../test/checks/gleam-lint.sh) selects the
  default, `--review`, or `--all` profile.
- [`tools/lint/test.sh`](test.sh) runs the rule suites from the repository root.

See [the gleam lint reference](../../robot-docs/gleam-lint.md).
