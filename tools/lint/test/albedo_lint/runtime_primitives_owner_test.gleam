//// Parser-based tests for runtime primitive ownership rules:
//// - `albedo_atomics_owner`: BEAM `atomics:*` bindings stay in
////   `albedo_process/atomic` with zero exceptions.

import albedo_lint/index
import albedo_lint/rules/atomics_owner
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "apps/albedo/src/albedo/session/fixture.gleam"

const sdk = "packages/albedo_sdk/src/albedo_sdk/fixture.gleam"

const ext = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

const atomic_owner = "packages/albedo_process/src/albedo_process/atomic.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rules against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  test_atomics_owner(root)
  Nil
}

fn test_atomics_owner(root: String) -> Nil {
  let bind = fn(function) {
    "@external(erlang, \"atomics\", \""
    <> function
    <> "\")\nfn raw(ref: a, index: Int) -> Int\n"
  }
  let new_src = bind("new")
  let get_src = bind("get")
  let cas_src = bind("compare_exchange")
  let other_src =
    "@external(erlang, \"erlang\", \"process_info\")\nfn info(pid: a, item: b) -> c\n"

  // Any atomics:* external is flagged across daemon, SDK, extension, and
  // other albedo_process modules.
  check(root, atomics_owner.rule, daemon, new_src, 1)
  check(root, atomics_owner.rule, sdk, get_src, 1)
  check(root, atomics_owner.rule, ext, cas_src, 1)
  check(
    root,
    atomics_owner.rule,
    "packages/albedo_process/src/albedo_process.gleam",
    get_src,
    1,
  )

  // Unrelated externals pass.
  check(root, atomics_owner.rule, daemon, other_src, 0)

  // Owner module is exempt.
  list.each([new_src, get_src, cas_src], fn(src) {
    check(root, atomics_owner.rule, atomic_owner, src, 0)
  })

  // Test files are exempt.
  check(
    root,
    atomics_owner.rule,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    get_src,
    0,
  )
  check(
    root,
    atomics_owner.rule,
    "packages/albedo_process/test/albedo_process/fixture_test.gleam",
    new_src,
    0,
  )
  check(
    root,
    atomics_owner.rule,
    "extensions/demo/test/albedo_ext_demo/fixture_test.gleam",
    cas_src,
    0,
  )

  // Twin-file safety: an identical source in the owner or a test file must
  // never hide a finding in a non-exempt source module.
  check_pair(root, atomics_owner.rule, atomic_owner, daemon, get_src, 1)
  check_pair(
    root,
    atomics_owner.rule,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    new_src,
    1,
  )
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_pair(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  exempt_path: String,
  checked_path: String,
  source: String,
  count: Int,
) -> Nil {
  let exempt_file = write_fixture(root, exempt_path, source)
  let checked_file = write_fixture(root, checked_path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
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
