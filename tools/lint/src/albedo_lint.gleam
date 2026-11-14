//// glinter with albedo's own rules. `test/gleam-lint.sh --albedo` runs it
//// against the checkout; the rules are configured in the root gleam.toml
//// next to the built-in ones.

import albedo_lint/index
import albedo_lint/rules/clock
import albedo_lint/rules/core_extension_import
import albedo_lint/rules/extension_cross_import
import albedo_lint/rules/extension_daemon_import
import albedo_lint/rules/extension_external
import albedo_lint/rules/extension_harness_import
import albedo_lint/rules/sdk_daemon_import
import albedo_lint/rules/table_ownership
import albedo_lint/rules/text_scalars
import argv
import glinter

pub fn main() -> Nil {
  let index = index.build(project_root(argv.load().arguments))
  glinter.run(extra_rules: [
    text_scalars.rule(index),
    clock.rule(index),
    extension_daemon_import.rule(index),
    extension_harness_import.rule(index),
    extension_external.rule(index),
    extension_cross_import.rule(index),
    core_extension_import.rule(index),
    sdk_daemon_import.rule(index),

    table_ownership.rule(index),
  ])
}

fn project_root(arguments: List(String)) -> String {
  case arguments {
    ["--project", directory, ..] -> directory
    [_, ..rest] -> project_root(rest)
    [] -> "."
  }
}
