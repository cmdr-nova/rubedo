//// Tests for `albedo_unused_exports`: fast index-backed dead-export detection
//// for `pub fn` and `pub const` across first-party source modules.

import albedo_lint/index
import albedo_lint/rules/unused_exports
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

pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  dead_pub_fn_and_const_flagged(root <> "/dead")
  qualified_and_aliased_references(root <> "/qualified")
  unqualified_and_aliased_unqualified_references(root <> "/unqualified")
  test_file_references_count(root <> "/test_refs")
  expression_positions_count(root <> "/expr_positions")
  erlang_and_external_references(root <> "/erlang_refs")
  atom_mfa_and_shipment_references(root <> "/mfa_shipment")
  exemptions_and_private_definitions(root <> "/exemptions")
  top_level_test_and_nested_src_test(root <> "/test_scope")
  twin_file_safety(root <> "/twins")
  Nil
}

fn dead_pub_fn_and_const_flagged(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  let source =
    "pub const dead_limit = 42
const private_limit = 7

pub fn dead_helper() -> Int {
  internal_only() + private_limit
}

pub fn used_only_locally() -> Int {
  1
}

fn internal_only() -> Int {
  used_only_locally()
}
"
  write(root, "apps/albedo/src/albedo/sample.gleam", source)
  check_messages(root, source, [
    "Public constant 'dead_limit' is never used by another module",
    "Public function 'dead_helper' is never used by another module",
    "Public function 'used_only_locally' is never used by another module",
  ])
}

fn qualified_and_aliased_references(root: String) -> Nil {
  write(root, "packages/albedo_demo/gleam.toml", "name = \"albedo_demo\"\n")
  let target =
    "pub const default_port = 8080
pub const unused_port = 9090
pub fn connect() -> Int { default_port }
pub fn disconnect() -> Int { 0 }
pub fn stale() -> Int { 1 }
"
  write(root, "packages/albedo_demo/src/albedo_demo/net.gleam", target)
  write(
    root,
    "packages/albedo_demo/src/albedo_demo/caller_a.gleam",
    "import albedo_demo/net\npub fn main() -> Int { net.connect() + net.default_port }\n",
  )
  write(
    root,
    "packages/albedo_demo/src/albedo_demo/caller_b.gleam",
    "import albedo_demo/net as n\npub fn main() -> Int { n.disconnect() }\n",
  )
  check_messages(root, target, [
    "Public constant 'unused_port' is never used by another module",
    "Public function 'stale' is never used by another module",
  ])
}

fn unqualified_and_aliased_unqualified_references(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  let target =
    "pub const alpha = 1
pub const beta = 2
pub fn direct() -> Int { 1 }
pub fn renamed() -> Int { 2 }
pub fn orphan() -> Int { 3 }
"
  write(root, "apps/albedo/src/albedo/items.gleam", target)
  write(
    root,
    "apps/albedo/src/albedo/consumer.gleam",
    "import albedo/items.{alpha, beta as b, direct, renamed as r}
pub fn main() -> Int { alpha + b + direct() + r() }
",
  )
  check_messages(root, target, [
    "Public function 'orphan' is never used by another module",
  ])
}

fn test_file_references_count(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(root, "tools/lint/gleam.toml", "name = \"albedo_lint\"\n")
  let app_target =
    "pub fn test_helper() -> Int { 1 }
pub fn dead_fn() -> Int { 2 }
"
  let tool_target =
    "pub fn tool_helper() -> Int { 1 }
pub fn dead_tool_fn() -> Int { 2 }
"
  write(root, "apps/albedo/src/albedo/helpers.gleam", app_target)
  write(
    root,
    "apps/albedo/test/albedo/helpers_test.gleam",
    "import albedo/helpers\npub fn helper_test() { helpers.test_helper() }\n",
  )
  write(root, "tools/lint/src/albedo_lint/util.gleam", tool_target)
  write(
    root,
    "tools/lint/test/albedo_lint/util_test.gleam",
    "import albedo_lint/util\npub fn util_test() { util.tool_helper() }\n",
  )
  check_messages(root, app_target, [
    "Public function 'dead_fn' is never used by another module",
  ])
  check_messages(root, tool_target, [
    "Public function 'dead_tool_fn' is never used by another module",
  ])
}

fn expression_positions_count(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  let target =
    "pub const in_const = 1
pub const in_bits = 8
pub fn in_pipe(x: Int) -> Int { x }
pub fn in_capture(x: Int, y: Int) -> Int { x + y }
pub fn in_assert() -> String { \"fail\" }
pub fn in_record_update() -> Int { 3 }
pub fn in_guard() -> Int { 4 }
pub fn never_touched() -> Int { 5 }
"
  write(root, "apps/albedo/src/albedo/exprs.gleam", target)
  write(
    root,
    "apps/albedo/src/albedo/use_exprs.gleam",
    "import albedo/exprs
pub type Box { Box(n: Int) }
const c = exprs.in_const
pub fn main(b: Box) -> Int {
  let _ = <<1:size(exprs.in_bits)>>
  let f = exprs.in_capture(_, 1)
  let b2 = Box(..b, n: exprs.in_record_update())
  assert b2.n > 0 as exprs.in_assert()
  case c {
    v if v == exprs.in_guard() -> v |> exprs.in_pipe
    _ -> f(b2.n)
  }
}
",
  )
  check_messages(root, target, [
    "Public function 'never_touched' is never used by another module",
  ])
}

fn erlang_and_external_references(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  let target =
    "pub fn called_quoted_erl() -> Nil { Nil }
pub fn called_unquoted_erl() -> Nil { Nil }
pub fn called_via_external() -> Nil { Nil }
pub fn uncalled() -> Nil { Nil }
"
  write(root, "apps/albedo/src/albedo/bridge/hooks.gleam", target)
  write(
    root,
    "apps/albedo/src/albedo/bridge/hooks_ffi.erl",
    "-module(hooks_ffi).
run() ->
  'albedo@bridge@hooks':called_quoted_erl(),
  albedo@bridge@hooks:called_unquoted_erl().
",
  )
  write(
    root,
    "apps/albedo/src/albedo/bridge/caller.gleam",
    "@external(erlang, \"albedo@bridge@hooks\", \"called_via_external\")
fn invoke() -> Nil
pub fn main() -> Nil { invoke() }
",
  )
  check_messages(root, target, [
    "Public function 'uncalled' is never used by another module",
  ])
}

fn atom_mfa_and_shipment_references(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(root, "packages/albedo_proc/gleam.toml", "name = \"albedo_proc\"\n")
  let seal_target =
    "pub fn seal_build(dir: String) -> String { dir }
pub fn dead_seal() -> Nil { Nil }
"
  write(root, "apps/albedo/src/albedo/lifecycle/build.gleam", seal_target)
  write(
    root,
    "apps/albedo/shipment.nix",
    "-eval '{ok, nil} = albedo@lifecycle@build:seal_build(Dir), halt().'\n",
  )
  let lock_target =
    "pub fn loop(state: Int) -> Int { state }
pub fn dead_lock() -> Nil { Nil }
"
  write(root, "packages/albedo_proc/src/albedo_proc/lock.gleam", lock_target)
  write(
    root,
    "apps/albedo/test/albedo/lock_trace_test.gleam",
    "import gleam/erlang/atom
pub fn trace_test() {
  let mfa = #(atom.create(\"albedo_proc@lock\"), atom.create(\"loop\"), 1)
  mfa
}
",
  )
  check_messages(root, seal_target, [
    "Public function 'dead_seal' is never used by another module",
  ])
  check_messages(root, lock_target, [
    "Public function 'dead_lock' is never used by another module",
  ])
}

fn exemptions_and_private_definitions(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(root, "extensions/demo/gleam.toml", "name = \"albedo_ext_demo\"\n")
  write(root, "packages/albedo_sdk/gleam.toml", "name = \"albedo_sdk\"\n")

  // `pub fn main` and private definitions are exempt.
  let main_src =
    "const private_val = 1
fn private_fn() -> Int { private_val }
pub fn main() -> Int { private_fn() }
"
  write(root, "apps/albedo/src/albedo/cli.gleam", main_src)
  check_messages(root, main_src, [])

  // Generated Marmot modules are exempt.
  let generated_src =
    "pub const fragment = \"AND 1 = 1\"
pub fn unused_query() -> Nil { Nil }
"
  write(
    root,
    "apps/albedo/src/albedo/generated/sql/demo_sql.gleam",
    generated_src,
  )
  check_messages(root, generated_src, [])

  // Extension `pub const tables` is exempt (read by albedo_table_ownership),
  // whereas an unused `pub const tables` in a non-extension core module IS flagged.
  let ext_tables = "pub const tables = [\"demo_items\"]\n"
  write(root, "extensions/demo/src/albedo_ext_demo/ledger.gleam", ext_tables)
  check_messages(root, ext_tables, [])

  let core_tables = "pub const tables = [\"core_items\"]\n"
  write(root, "apps/albedo/src/albedo/core_tables_unused.gleam", core_tables)
  check_messages(root, core_tables, [
    "Public constant 'tables' is never used by another module",
  ])

  // `albedo_sdk/capability` metadata constants parsed by capability_table are exempt.
  let cap_src =
    "pub const fields = []
pub const functions = []
pub const session_functions = []
pub const other_unused = []
"
  write(root, "packages/albedo_sdk/src/albedo_sdk/capability.gleam", cap_src)
  check_messages(root, cap_src, [
    "Public constant 'other_unused' is never used by another module",
  ])
}

fn top_level_test_and_nested_src_test(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  // Top-level test files are not source modules, so their `*_test` exports are ignored.
  let top_test = "pub fn something_test() -> Nil { Nil }\n"
  write(root, "apps/albedo/test/albedo/something_test.gleam", top_test)
  check_messages(root, top_test, [])

  // A `test/` directory nested under `src/` IS production source and IS checked.
  let nested_src_test = "pub fn nested_unused() -> Nil { Nil }\n"
  write(root, "apps/albedo/src/albedo/test/nested_probe.gleam", nested_src_test)
  check_messages(root, nested_src_test, [
    "Public function 'nested_unused' is never used by another module",
  ])
}

fn twin_file_safety(root: String) -> Nil {
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  // Identical file in `test/` must not hide a dead export in `src/`.
  let twin_src = "pub fn twin_dead() -> Nil { Nil }\n"
  write(root, "apps/albedo/test/albedo/twin_test.gleam", twin_src)
  write(root, "apps/albedo/src/albedo/twin.gleam", twin_src)
  check_messages(root, twin_src, [
    "Public function 'twin_dead' is never used by another module",
  ])

  // Two identical `src/` modules where only one is referenced: the unreferenced
  // module's dead export must still be reported.
  let dup_src = "pub fn shared_shape() -> Int { 1 }\n"
  write(root, "apps/albedo/src/albedo/dup_a.gleam", dup_src)
  write(root, "apps/albedo/src/albedo/dup_b.gleam", dup_src)
  write(
    root,
    "apps/albedo/src/albedo/use_dup_a.gleam",
    "import albedo/dup_a\npub fn main() -> Int { dup_a.shared_shape() }\n",
  )
  check_messages(root, dup_src, [
    "Public function 'shared_shape' is never used by another module",
  ])
}

fn check_messages(root: String, source: String, expected: List(String)) -> Nil {
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let actual =
    rule.run_on_module(unused_exports.rule(indexed), module, source)
    |> list.sort(fn(left, right) {
      int.compare(
        rule.error_location(left).start,
        rule.error_location(right).start,
      )
    })
    |> list.map(rule.error_message)
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        root
        <> ": expected "
        <> int.to_string(list.length(expected))
        <> " findings "
        <> string.inspect(expected)
        <> ", got "
        <> string.inspect(actual),
      )
      panic as "unexpected albedo_unused_exports findings"
    }
  }
}

fn write(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
