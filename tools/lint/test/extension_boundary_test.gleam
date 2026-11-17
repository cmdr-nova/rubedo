//// Parses real imports and attributes to catch boundary visitor regressions.
//// Daemon scenarios cannot exercise lint policy or native-file indexing.

import albedo_lint/index
import albedo_lint/rules/core_extension_import
import albedo_lint/rules/extension_cross_import
import albedo_lint/rules/extension_daemon_import
import albedo_lint/rules/extension_external
import albedo_lint/rules/extension_harness_import
import albedo_lint/rules/sdk_daemon_import
import argv
import glance
import gleam/list
import gleam/string
import glinter/rule
import simplifile

pub fn main() {
  let assert [root] = argv.load().arguments
  let directory = root <> "/src/albedo/harness/extensions/alpha/nested"
  let assert Ok(_) = simplifile.create_directory_all(directory)
  let assert Ok(_) =
    simplifile.write(directory <> "/alpha_native.erl", "-module(alpha_native).")
  let other = root <> "/src/albedo/harness/extensions/beta"
  let assert Ok(_) = simplifile.create_directory_all(other)
  let assert Ok(_) =
    simplifile.write(other <> "/beta_native.erl", "-module(beta_native).")
  let sdk = root <> "/src/albedo/harness/sdk"
  let assert Ok(_) = simplifile.create_directory_all(sdk)
  let assert Ok(_) =
    simplifile.write(sdk <> "/sdk_native.erl", "-module(sdk_native).")
  use indexed <- index.scoped(root)
  let assert Ok("alpha") = index.native_owner(indexed, "alpha_native")
  let assert Ok("beta") = index.native_owner(indexed, "beta_native")
  let assert Error(_) = index.native_owner(indexed, "sdk_native")

  check(
    root,
    extension_daemon_import.rule,
    "alpha/imports.gleam",
    "import albedo/daemon/mail",
    1,
  )
  check(
    root,
    extension_daemon_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/sdk/store\nimport albedo/harness/sdk/http_api\nimport albedo/daemon/http_api",
    1,
  )
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/runtime/catalog\nimport albedo/harness/runtime/preparation",
    2,
  )
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/sdk/http\nimport albedo/harness/extensions/alpha/helper\nimport albedo/harness/sdk/location\nimport albedo/harness/sdk/hosts\nimport albedo/harness/sdk/worktree\nimport albedo/harness/sdk/compaction\nimport albedo/harness/sdk/cache_ttl\nimport albedo/harness/sdk/capabilities\nimport albedo/harness/sdk/kernel\nimport albedo/harness/sdk/selection\nimport albedo/harness/sdk/skills/catalog",
    0,
  )
  // Workspace and host checks and the worktree service reach extensions
  // through the `hosts` and `worktrees` capabilities, not imports: no harness
  // module outside the SDK is allowed.
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/location\nimport albedo/harness/locations\nimport albedo/harness/ssh\nimport albedo/harness/worktree\nimport albedo/harness/local_run",
    5,
  )
  // A session's project files, instructions and preferences reach a
  // preparation through `extension.Preparation`, not imports.
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/project_files\nimport albedo/harness/instruction_files\nimport albedo/harness/capability_preferences",
    3,
  )
  // The selection, job book and recorded processes reach extensions as
  // capabilities, not imports.
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/extension/selection\nimport albedo/harness/kernel/jobs\nimport albedo/harness/kernel/resources",
    3,
  )
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/kernel\nimport albedo/harness/kernel/journal\nimport albedo/harness/kernel/link\nimport albedo/harness/kernel/jobs/private",
    4,
  )
  // A directory named for the harness base is an extension like any other.
  check(
    root,
    extension_harness_import.rule,
    "python/imports.gleam",
    "import albedo/harness/kernel\nimport albedo/harness/kernel/journal\nimport albedo/harness/kernel/tool\nimport albedo/harness/kernel/base\nimport albedo/harness/kernel/link",
    5,
  )
  check(
    root,
    extension_harness_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/kernels\nimport albedo/harness/skills/catalog\nimport albedo/harness/skillset/catalog",
    3,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/daemon/quota.gleam",
    "import albedo/harness/extensions/codex/accounts\nimport albedo/harness/extensions/openai/extension",
    2,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/daemon/mail.gleam",
    "import albedo/harness/extensions/mcp/extension\nimport albedo/harness/sdk/http",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/harness/sdk/command.gleam",
    "import albedo/harness/extensions/skills/catalog",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/harness/extensions.gleam",
    "import albedo/harness/extensions/run/extension",
    0,
  )
  check_at(
    root,
    core_extension_import.rule,
    "test/core_copy.gleam",
    "import albedo/harness/extensions/run/jobs as copied",
    0,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/daemon/forms.gleam",
    "import albedo/harness/extensions/beta/helper as aliased\nimport albedo/harness/extensions/beta/types.{type Thing, make}\nimport albedo/harness/extensions/beta/multi.{\n  type Other,\n  build,\n}",
    3,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/harness/extensions_index.gleam",
    "import albedo/harness/extensions/beta/helper",
    1,
  )
  let assert Ok(_) =
    simplifile.create_directory_all(
      root <> "/src/albedo/harness/extensions/antigravity",
    )
  let assert Ok(_) =
    simplifile.write(
      root
        <> "/src/albedo/harness/extensions/antigravity/albedo_antigravity.erl",
      "-module(albedo_antigravity).",
    )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/daemon/quota.gleam",
    "@external(erlang, \"albedo_antigravity\", \"heal\")\nfn heal() -> Nil\n@external(erlang, \"sdk_native\", \"run\")\nfn run() -> Nil",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/daemon/quota.gleam",
    "@external(erlang, \"alpha_native\", \"run\")\nfn run() -> Nil",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/harness/sdk/oauth.gleam",
    "@external(erlang, \"albedo_antigravity\", \"heal\")\nfn heal() -> Nil",
    1,
  )
  let assert Ok(_) =
    simplifile.create_directory_all(root <> "/src/albedo/daemon")
  let assert Ok(_) =
    simplifile.write(
      root <> "/src/albedo/daemon/daemon_native.erl",
      "-module(daemon_native).",
    )
  check_at(
    root,
    sdk_daemon_import.rule,
    "src/albedo/harness/sdk/reach.gleam",
    "import albedo/daemon/mail as mailbox\nimport albedo/daemon/bus.{publish}\n@external(erlang, \"daemon_native\", \"run\")\nfn run() -> Nil",
    3,
  )
  check_at(
    root,
    sdk_daemon_import.rule,
    "src/albedo/harness/sdk/clean.gleam",
    "import albedo/harness/sdk/store\nimport albedo/harness/location\n@external(erlang, \"sdk_native\", \"run\")\nfn run() -> Nil",
    0,
  )
  check_at(
    root,
    sdk_daemon_import.rule,
    "src/albedo/daemon/mail.gleam",
    "import albedo/daemon/bus\n@external(erlang, \"daemon_native\", \"run\")\nfn run() -> Nil",
    0,
  )
  check(
    root,
    core_extension_import.rule,
    "alpha/core.gleam",
    "import albedo/harness/extensions/beta/extension",
    0,
  )
  check(
    root,
    extension_cross_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/extensions/beta/helper",
    1,
  )
  check(
    root,
    extension_cross_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/extensions/alpha/nested/helper\nimport albedo/harness/sdk/http",
    0,
  )
  check(
    root,
    extension_cross_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/extensions/models/catalogue\nimport albedo/harness/extensions/lcm/core\nimport albedo/harness/extensions/lcm/graph\nimport albedo/harness/extensions/rolling/strategy\nimport albedo/harness/extensions/memory/linked",
    0,
  )
  check(
    root,
    extension_cross_import.rule,
    "alpha/imports.gleam",
    "import albedo/harness/extensions/models/extension\nimport albedo/harness/extensions/run/jobs\nimport albedo/harness/extensions/rolling/extension",
    3,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"erlang\", \"system_time\")\npub fn now() -> Int",
    1,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"beta_native\", \"run\")\npub fn run() -> Nil",
    1,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"sdk_native\", \"run\")\npub fn run() -> Nil",
    1,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"alpha_native\", \"run\")\npub fn run() -> Nil",
    0,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(javascript, \"other\", \"run\")\npub fn run() -> Nil",
    0,
  )
  list.each(
    [
      extension_daemon_import.rule,
      extension_harness_import.rule,
      extension_cross_import.rule,
      extension_external.rule,
    ],
    fn(make_rule) {
      check(
        root,
        make_rule,
        "../sdk/host.gleam",
        "import albedo/daemon/mail\nimport albedo/harness/sdk/context_limits\nimport albedo/harness/extensions/beta/helper\n@external(erlang, \"erlang\", \"system_time\")\npub fn now() -> Int",
        0,
      )
    },
  )
  // A workspace package under packages/ is a declared dependency: extensions
  // and core import its Gleam API, but no extension binds its Erlang module.
  list.each(
    [
      extension_daemon_import.rule,
      extension_harness_import.rule,
      extension_cross_import.rule,
      core_extension_import.rule,
    ],
    fn(make_rule) {
      check(
        root,
        make_rule,
        "alpha/imports.gleam",
        "import aws_sigv4.{type Credentials}\nimport aws_event_stream as eventstream",
        0,
      )
    },
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"aws_sigv4\", \"sign\")\npub fn sign() -> Nil",
    1,
  )
  let source =
    "import albedo/daemon/mail as mailbox\nimport albedo/harness/runtime/catalog.{type Catalog}\nimport albedo/harness/extensions/beta/helper\n@external(erlang, \"alpha_native\", \"run\")\npub fn run() -> Nil"
  let assert Ok(_) = simplifile.create_directory_all(root <> "/test")
  let assert Ok(_) = simplifile.write(root <> "/test/copy.gleam", source)
  let assert Ok(_) = simplifile.write(other <> "/copy.gleam", source)
  list.each(
    [
      extension_daemon_import.rule,
      extension_harness_import.rule,
      extension_cross_import.rule,
      extension_external.rule,
    ],
    fn(make_rule) { check(root, make_rule, "alpha/imports.gleam", source, 1) },
  )
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  relative: String,
  source: String,
  count: Int,
) {
  check_at(
    root,
    make_rule,
    "src/albedo/harness/extensions/" <> relative,
    source,
    count,
  )
}

/// Check a source written at a path relative to the fixture root.
fn check_at(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let assert True = list.length(errors) == count
}
