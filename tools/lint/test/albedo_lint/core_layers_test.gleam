//// Parses fixture modules and checks the real checkout against
//// `albedo_core_layers`: tier ordering inside `apps/albedo/src/albedo`,
//// zero-exception adapter/server/entrypoint boundaries, audited upward edges,
//// twin-file safety, and stale-edge detection.

import albedo_lint/index
import albedo_lint/rules/core_layers
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory and the real checkout.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // Zero-exception HTTP boundary: only `albedo/http/*` and `albedo/lifecycle/*`
  // may import `albedo/http/*`. Even an explicit edge entry cannot excuse it.
  check(
    root,
    "apps/albedo/src/albedo/session/leak.gleam",
    "import albedo/http/http_api\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/composition/leak.gleam",
    "import albedo/http/http_wire\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/observation/leak.gleam",
    "import albedo/http/http_transcript\n",
    1,
  )
  check_with(
    root,
    [#("albedo/session/leak", "albedo/http/http_api", "forbidden")],
    "apps/albedo/src/albedo/session/leak.gleam",
    "import albedo/http/http_api\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/route_a.gleam",
    "import albedo/http/http_api\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/server.gleam",
    "import albedo/http/http_api\n",
    0,
  )

  // Zero-exception server boundary: only `albedo/lifecycle/*` and root `albedo`
  // may import `albedo/lifecycle/server`, even if listed in `edges`.
  check(
    root,
    "apps/albedo/src/albedo/storage/leak.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/leak.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check_with(
    root,
    [#("albedo/storage/leak", "albedo/lifecycle/server", "forbidden")],
    "apps/albedo/src/albedo/storage/leak.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/boot_helper.gleam",
    "import albedo/lifecycle/server\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo.gleam",
    "import albedo/lifecycle/server\nimport albedo/storage/storage_cli\n",
    0,
  )
  // A nested `albedo/albedo/*` module is NOT the root `albedo` module: it does
  // not get tier 7 or the `albedo/lifecycle/server` exemption.
  check(
    root,
    "apps/albedo/src/albedo/albedo/probe.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/albedo/probe.gleam",
    "import albedo/refusal\n",
    1,
  )

  // Zero-exception root entrypoint boundary: nothing may import `albedo`.
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/caller.gleam",
    "import albedo\n",
    1,
  )
  check_with(
    root,
    [#("albedo/lifecycle/caller", "albedo", "forbidden")],
    "apps/albedo/src/albedo/lifecycle/caller.gleam",
    "import albedo\n",
    1,
  )

  // Leaf tiers (0 and 1): no upward or cross-subsystem same-tier imports.
  check(
    root,
    "apps/albedo/src/albedo/generated/sql/sample_sql.gleam",
    "import albedo/refusal\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/accounts/sample.gleam",
    "import albedo/generated/sql/accounts/quota_sql\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/accounts/sample.gleam",
    "import albedo/network/trust\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/network/sample.gleam",
    "import albedo/refusal\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/refusal.gleam",
    "import albedo/storage/operations\n",
    1,
  )

  // Tier 2..5 downward and peer imports pass; unlisted upward imports fail.
  check(
    root,
    "apps/albedo/src/albedo/storage/sample.gleam",
    "import albedo/generated/sql/storage/mail_sql\nimport albedo/refusal\nimport albedo/workspace/disk\nimport albedo/usage/usage\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/storage/sample.gleam",
    "import albedo/session/registry\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/kernel/sample.gleam",
    "import albedo/network/trust\nimport albedo/workspace/ssh\nimport albedo/commands/shell_commands\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/kernel/sample.gleam",
    "import albedo/runtime/state\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/session/sample.gleam",
    "import albedo/storage/mail\nimport albedo/history/projection\nimport albedo/runtime/catalog\nimport albedo/network/webhook_intake\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/session/sample.gleam",
    "import albedo/lifecycle/standby\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/sample.gleam",
    "import albedo/session/registry\nimport albedo/history/projection\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/sample.gleam",
    "import albedo/lifecycle/boot_code\n",
    1,
  )

  // Audited upward edges allow only the exact listed pair.
  check(
    root,
    "apps/albedo/src/albedo/settings/core_settings.gleam",
    "import albedo/session/family\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/settings/core_settings.gleam",
    "import albedo/session/registry\n",
    1,
  )

  // Unclassified core subsystems are flagged when participating in albedo/* imports.
  check(
    root,
    "apps/albedo/src/albedo/mystery/sample.gleam",
    "import albedo/refusal\n",
    1,
  )
  // Modules with no `albedo/*` imports (such as standalone fixtures) are unaffected.
  check(
    root,
    "apps/albedo/src/albedo/mystery/standalone.gleam",
    "import gleam/list\n",
    0,
  )

  // Tests and non-core packages are outside `albedo_core_layers`.
  check(
    root,
    "apps/albedo/test/albedo/storage/sample_test.gleam",
    "import albedo/http/http_api\nimport albedo/lifecycle/server\n",
    0,
  )
  check(
    root,
    "packages/albedo_sdk/src/albedo_sdk/sample.gleam",
    "import gleam/list\n",
    0,
  )

  // Twin-file safety: an exempt test or allow-listed module with identical
  // source never hides a violation in another core module.
  check_pair(
    root,
    "apps/albedo/test/albedo/storage/twin_test.gleam",
    "apps/albedo/src/albedo/storage/twin.gleam",
    "import albedo/http/http_api\n",
    1,
  )
  check_pair(
    root,
    "apps/albedo/src/albedo/settings/core_settings.gleam",
    "apps/albedo/src/albedo/settings/other.gleam",
    "import albedo/session/family\n",
    1,
  )

  // Stale-edge detection distinguishes stale, missing, unneeded, forbidden,
  // unreadable, and parse-error cases.
  let stale_root = root <> "/stale"
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/settings/core_settings.gleam",
      "import albedo/session/family\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/storage/broken.gleam",
      "pub fn (\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/storage/mystery_user.gleam",
      "import albedo/mystery/target\n",
    )
  let unreadable_dir =
    stale_root <> "/apps/albedo/src/albedo/storage/unreadable.gleam"
  let assert Ok(_) = simplifile.create_directory_all(unreadable_dir)

  let problems =
    core_layers.stale_edges(stale_root, [
      #("albedo/settings/core_settings", "albedo/session/family", "valid"),
      #(
        "albedo/settings/core_settings",
        "albedo/model_loop/repetition",
        "stale",
      ),
      #("albedo/storage/absent", "albedo/session/family", "missing"),
      #("albedo/session/sample", "albedo/storage/mail", "unneeded"),
      #("albedo/session/sample", "albedo/http/http_api", "forbidden http"),
      #("albedo/storage/sample", "albedo/lifecycle/server", "forbidden server"),
      #("albedo/storage/mystery_user", "albedo/mystery/target", "unclassified"),
      #("albedo/storage/broken", "albedo/session/family", "parse error"),
      #("albedo/storage/unreadable", "albedo/session/family", "unreadable"),
    ])

  let assert True =
    list.contains(
      problems,
      core_layers.ParseError("apps/albedo/src/albedo/storage/broken.gleam"),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.UnreadableFile(
        "apps/albedo/src/albedo/storage/unreadable.gleam",
        simplifile.Eisdir,
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.StaleEdge(
        "albedo/settings/core_settings",
        "albedo/model_loop/repetition",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.MissingModule(
        "albedo/storage/absent",
        "albedo/session/family",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.UnneededEdge("albedo/session/sample", "albedo/storage/mail"),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.ForbiddenEdge("albedo/session/sample", "albedo/http/http_api"),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.ForbiddenEdge(
        "albedo/storage/sample",
        "albedo/lifecycle/server",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.UnclassifiedEdge(
        "albedo/storage/mystery_user",
        "albedo/mystery/target",
        "mystery",
      ),
    )
  let assert True = list.length(problems) == 8

  // Parse errors and unreadable files must not tell contributors to delete the entry.
  let assert True =
    !string.contains(
      core_layers.describe_stale(core_layers.ParseError(
        "apps/albedo/src/albedo/storage/broken.gleam",
      )),
      "Delete it",
    )
  let assert True =
    !string.contains(
      core_layers.describe_stale(core_layers.UnreadableFile(
        "apps/albedo/src/albedo/storage/unreadable.gleam",
        simplifile.Eisdir,
      )),
      "Delete it",
    )
  let assert True =
    string.contains(
      core_layers.describe_stale(core_layers.StaleEdge(
        "albedo/settings/core_settings",
        "albedo/model_loop/repetition",
      )),
      "core_layers.gleam",
    )
  let assert True =
    string.contains(
      core_layers.describe_stale(core_layers.MissingModule(
        "albedo/storage/absent",
        "albedo/session/family",
      )),
      "does not exist",
    )

  // Real checkout: every audited edge in `core_layers.edges` is live and needed.
  let assert [] = core_layers.stale_edges("../../", core_layers.edges)
  Nil
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  check_with(root, core_layers.edges, path, source, count)
}

fn check_with(
  root: String,
  edge_list: List(#(String, String, String)),
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(
      core_layers.rule_with(indexed, edge_list),
      module,
      source,
    )
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_pair(
  root: String,
  exempt_path: String,
  checked_path: String,
  source: String,
  count: Int,
) -> Nil {
  let exempt_file = write_fixture(root, exempt_path, source)
  let checked_file = write_fixture(root, checked_path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(core_layers.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(exempt_file)
  let assert Ok(_) = simplifile.delete(checked_file)
  assert_count(checked_path, errors, count)
}

fn write_fixture(root: String, path: String, source: String) -> String {
  case string.split(path, "/") {
    [workspace, package, ..]
      if workspace == "apps"
      || workspace == "packages"
      || workspace == "extensions"
    -> {
      let package_dir = root <> "/" <> workspace <> "/" <> package
      let assert Ok(_) = simplifile.create_directory_all(package_dir)
      let assert Ok(_) =
        simplifile.write(
          package_dir <> "/gleam.toml",
          "name = \"" <> package <> "\"\n",
        )
      Nil
    }
    _ -> Nil
  }
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  file
}

fn assert_count(path: String, errors: List(rule.RuleError), count: Int) -> Nil {
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}
