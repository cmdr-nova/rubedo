//// The lint follows code into workspace packages. Fixtures use the SDK and
//// extension package module names. Forbidden operations must be refused there,
//// and `albedo_package_external` must bind a package to its own Erlang and
//// OTP. A rule keyed to a fixed source path would pass these silently.

import albedo_lint/capability_table
import albedo_lint/index
import albedo_lint/layout
import albedo_lint/rules/clock
import albedo_lint/rules/core_extension_import
import albedo_lint/rules/extension_external
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/package_external
import albedo_lint/rules/process_registration
import albedo_lint/rules/table_ownership
import albedo_lint/rules/text_decisions
import albedo_lint/rules/text_scalars
import albedo_lint/rules/token_estimates
import argv
import glance
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

/// An extension package whose modules took the package's name.
const renamed = "extensions/demo/src/albedo_ext_demo/"

/// The SDK's modules in its package, renamed to `albedo_sdk/<name>`.
const sdk = "packages/albedo_sdk/src/albedo_sdk/"

/// A general workspace package.
const helper = "packages/albedo_demo/"

const helper_config =
  "name = \"albedo_demo\"
version = \"0.1.0\"
target = \"erlang\"

[dependencies]
gleam_stdlib = \">= 1.0.0 and < 2.0.0\"
# A comment is not a dependency = \"x\"
albedo_other = { path = \"../albedo_other\" }

[dev_dependencies]
gleeunit = \">= 1.0.0 and < 2.0.0\"
"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) {
  let assert Ok(_) = simplifile.create_directory_all(root)
  layout_names_modules()
  write(root, helper <> "gleam.toml", helper_config)
  write(root, helper <> "src/albedo_demo_ffi.erl", "-module(albedo_demo_ffi).")
  write(
    root,
    helper <> "test/albedo_demo_fixture.erl",
    "-module(albedo_demo_fixture).",
  )
  write(root, "packages/albedo_other/gleam.toml", "name = \"albedo_other\"\n")
  write(
    root,
    "packages/albedo_other/src/albedo_other_ffi.erl",
    "-module(albedo_other_ffi).",
  )
  write(root, "extensions/demo/gleam.toml", "name = \"albedo_ext_demo\"\n")
  write(
    root,
    "extensions/demo/src/albedo_ext_demo_ffi.erl",
    "-module(albedo_ext_demo_ffi).",
  )
  write(
    root,
    "packages/albedo_sdk/gleam.toml",
    "name = \"albedo_sdk\"\n\n[dependencies]\nyamerl = \">= 0.10.0 and < 1.0.0\"\n",
  )
  index_reads_packages(root)
  package_bindings(root)
  moved_extensions(root)
  moved_extension_rules(root)
  moved_sdk(root)
  text_and_tokens(root)
  clock_and_duplicate_paths(root)
  capability_table_moves()
  real_extension_packages()
}

fn layout_names_modules() -> Nil {
  let assert Ok("a/b") = layout.module_of("src/a/b.gleam")
  let assert Ok("a/b") = layout.module_of("packages/p/src/a/b.gleam")
  let assert Ok("p_ffi") = layout.module_of("packages/p/src/p_ffi.erl")
  let assert Error(Nil) = layout.module_of("packages/p/test/a_test.gleam")
  let assert Error(Nil) = layout.module_of("test/a_test.gleam")
  let assert Error(Nil) = layout.module_of("elsewhere/p/src/a.gleam")
  let assert Ok("demo") = layout.extension_of(renamed <> "feature.gleam")
  let assert Ok("demo") =
    layout.extension_of("extensions/demo/src/albedo_ext_demo.gleam")
  let assert Ok("demo") =
    layout.extension_of("extensions/demo/src/albedo_ext_demo_ffi.erl")
  let assert Error(Nil) =
    layout.extension_of("extensions/demo/test/feature_test.gleam")
  let assert Ok("opencode_go") =
    layout.extension_of_module("albedo_ext_opencode_go/wire")
  let assert Error(Nil) = layout.extension_of(sdk <> "store.gleam")
  let assert True = layout.is_sdk(sdk <> "settings/declared.gleam")
  let assert False = layout.is_sdk("src/albedo_sdkx/store.gleam")
  let assert False = layout.is_sdk("src/albedo/workspace/worktree.gleam")
  let assert True =
    layout.is_registry(
      "packages/albedo/src/albedo/composition/extensions.gleam",
    )
  Nil
}

fn index_reads_packages(root: String) -> Nil {
  use indexed <- index.scoped(root)
  // An extension package owns its Erlang, under either module naming.
  let assert Ok("demo") = index.native_owner(indexed, "albedo_ext_demo_ffi")
  let assert Error(Nil) = index.native_owner(indexed, "albedo_demo_ffi")
  let assert Ok(package) = index.package(indexed, "packages/albedo_demo")
  let assert ["albedo_demo_ffi"] = package.natives
  let assert ["albedo_demo_fixture"] = package.test_natives
  let assert ["albedo_other", "gleam_stdlib"] = package.dependencies
  let assert ["gleeunit"] = package.dev_dependencies
  let assert True = index.is_otp(indexed, "ets")
  let assert False = index.is_otp(indexed, "albedo_demo_ffi")
  Nil
}

fn package_bindings(root: String) -> Nil {
  let source = helper <> "src/albedo_demo/binding.gleam"
  let test_ = helper <> "test/albedo_demo/binding_test.gleam"
  let bind = fn(module) {
    "@external(erlang, \"" <> module <> "\", \"f\")\npub fn f() -> Nil\n"
  }
  // Its own Erlang and OTP, such as the ets:new albedo_process/registry
  // makes for its callers (a reviewed `Facility` registration).
  check(root, package_external.rule, source, bind("albedo_demo_ffi"), 0)
  check(root, package_external.rule, source, bind("ets"), 0)
  check(root, package_external.rule, source, bind("erlang"), 0)
  // A compiled Gleam name, another package's Erlang, and an unknown module.
  check(root, package_external.rule, source, bind("albedo_process@registry"), 1)
  check(root, package_external.rule, source, bind("albedo_other_ffi"), 1)
  check(root, package_external.rule, source, bind("not_a_module"), 1)
  // A test's Erlang is the package's tests' to bind, not its source's.
  check(root, package_external.rule, source, bind("albedo_demo_fixture"), 1)
  check(root, package_external.rule, test_, bind("albedo_demo_fixture"), 0)
  // A Hex dependency's Erlang, only when the package names that dependency.
  check(root, package_external.rule, source, bind("gleam_stdlib"), 0)
  check(root, package_external.rule, source, bind("esqlite3"), 1)
  check(root, package_external.rule, source, bind("yamerl_constr"), 1)
  // albedo's own src/ is not a workspace package.
  check(
    root,
    package_external.rule,
    "src/albedo/session/binding.gleam",
    bind("albedo_other_ffi"),
    0,
  )
  // An extension package gets the strict extension rule on top: OTP passes
  // the package rule and is still refused for an extension.
  check(root, package_external.rule, renamed <> "native.gleam", bind("os"), 0)
  check(root, extension_external.rule, renamed <> "native.gleam", bind("os"), 1)
  check(
    root,
    extension_external.rule,
    renamed <> "native.gleam",
    bind("albedo_ext_demo_ffi"),
    0,
  )
}

fn moved_extensions(root: String) -> Nil {
  list.each([renamed], fn(directory) {
    check(
      root,
      extension_raw_store.rule,
      directory <> "store_use.gleam",
      "import albedo_sdk/store",
      1,
    )
  })
  // Only the registry may import an extension top module.
  check(
    root,
    core_extension_import.rule,
    "src/albedo/session/reach.gleam",
    "import albedo_ext_demo\nimport albedo_ext_demo/feature",
    2,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/composition/extensions.gleam",
    "import albedo_ext_demo",
    0,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/composition/extensions.gleam",
    "import albedo_ext_demo/feature",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/composition/extensions.gleam",
    "@external(erlang, \"albedo_ext_demo_ffi\", \"f\")\npub fn f() -> Nil\n",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "src/another_core_module.gleam",
    "import albedo_ext_demo",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/session/reach.gleam",
    "@external(erlang, \"albedo_ext_demo_ffi\", \"f\")\npub fn f() -> Nil\n",
    1,
  )
}

/// Every rule that holds an extension's code keeps holding it in its package,
/// under either module naming: native bindings, process
/// registration, clocks, text, token estimates, and tables. The capability
/// rule's package fixtures are in `capability_rules_test`, which loads the
/// real SDK they need.
fn moved_extension_rules(root: String) -> Nil {
  // A core table and a table another extension creates.
  write(root, "extensions/beta/gleam.toml", "name = \"albedo_ext_beta\"\n")
  write(
    root,
    "src/albedo/session/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS sessions(id)\"",
  )
  write(
    root,
    "extensions/beta/src/albedo_ext_beta/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS beta_things(id)\"\npub const tables = [\"beta_things\"]",
  )
  list.each([renamed], fn(directory) {
    // The package declares its tables where the index reads them.
    write(
      root,
      directory <> "schema.gleam",
      "pub const schema = \"CREATE TABLE IF NOT EXISTS demo_items(id)\"\npub const tables = [\"demo_items\"]",
    )
    let read = fn(table) {
      "pub fn read(db) { storage.rows(db, \"SELECT * FROM "
      <> table
      <> "\", [], d) }"
    }
    check(
      root,
      table_ownership.rule,
      directory <> "ledger.gleam",
      read("demo_items"),
      0,
    )
    check(
      root,
      table_ownership.rule,
      directory <> "ledger.gleam",
      read("sessions"),
      1,
    )
    check(
      root,
      table_ownership.rule,
      directory <> "ledger.gleam",
      read("beta_things"),
      2,
    )
    let assert Ok(_) =
      simplifile.delete(root <> "/" <> directory <> "schema.gleam")
    check(
      root,
      extension_external.rule,
      directory <> "native.gleam",
      "@external(erlang, \"os\", \"getenv\")\npub fn getenv(name: String) -> a\n",
      1,
    )
    check(
      root,
      process_registration.rule,
      directory <> "names.gleam",
      "@external(erlang, \"persistent_term\", \"put\")\npub fn put(key: a, value: b) -> Nil\n",
      1,
    )
    check(
      root,
      clock.rule,
      directory <> "timing.gleam",
      "@external(erlang, \"os\", \"system_time\")\npub fn now() -> Int\n",
      1,
    )
    check(
      root,
      text_scalars.rule,
      directory <> "cut.gleam",
      "import gleam/string\npub fn cut(text: String) { string.slice(text, 0, 10) }",
      1,
    )
    check(
      root,
      text_decisions.rule,
      directory <> "words.gleam",
      "import gleam/string\npub fn a(error: String) { string.contains(error, \"x\") }",
      1,
    )
    check(
      root,
      token_estimates.rule,
      directory <> "count.gleam",
      "import gleam/string\npub fn a(text: String) { string.byte_size(text) / 4 }",
      1,
    )
  })
  let assert Ok(_) =
    simplifile.delete(root <> "/src/albedo/session/schema.gleam")
  let assert Ok(_) =
    simplifile.delete(
      root <> "/extensions/beta/src/albedo_ext_beta/schema.gleam",
    )
  Nil
}

/// The extensions that moved into packages, in the real checkout: the index
/// finds each one's sources, tables, constructors, capabilities and Erlang
/// bindings in its package as it did in albedo's `src/`.
fn real_extension_packages() -> Nil {
  let root = "../../"
  let checklist = "extensions/checklist/src/albedo_ext_checklist/"
  let assert Ok("checklist") = layout.extension_of(checklist <> "ledger.gleam")
  let assert Ok("checklist") =
    layout.extension_of("extensions/checklist/src/albedo_ext_checklist.gleam")
  let assert True =
    list.contains(index.workspace_packages(root), "extensions/checklist")
  use indexed <- index.scoped(root)
  let assert Ok("checklist") =
    dict.get(index.table_owners(indexed), "checklist_items")
  let assert ["checklist_items"] = index.declared_by(indexed, "checklist")
  let assert [#(_, Ok(["Inbox", "SessionState"]))] =
    index.extensions_in(indexed, "checklist")
  let assert [#(_, Ok(["Sessions", "Worktrees"]))] =
    index.extensions_in(indexed, "worktrees")
  let assert [#(_, Ok([]))] = index.extensions_in(indexed, "git")
  // Memory's binding moved to its package's src/ under the package's name,
  // so only memory may bind it, and its old name is nobody's.
  let assert Ok("memory") = index.native_owner(indexed, "albedo_ext_memory_ffi")
  let assert Error(Nil) = index.native_owner(indexed, "albedo_memory")
  Nil
}

/// The SDK in its package. An import of albedo's modules there is a compile
/// error, so no lint rule looks for one. A binding to a daemon Erlang module
/// is `albedo_package_external`'s to refuse, and the other rules follow the
/// SDK's module names into the package.
fn moved_sdk(root: String) -> Nil {
  write(
    root,
    "src/albedo/session/albedo_daemon_native.erl",
    "-module(albedo_daemon_native).",
  )
  check(
    root,
    package_external.rule,
    sdk <> "reach.gleam",
    "@external(erlang, \"albedo_daemon_native\", \"run\")\npub fn run() -> Nil\n",
    1,
  )
  // OTP, and yamerl's parser, which the SDK declares, stay allowed.
  check(
    root,
    package_external.rule,
    sdk <> "skills/frontmatter.gleam",
    "@external(erlang, \"yamerl_constr\", \"string\")\npub fn parse(text: String) -> a\n@external(erlang, \"application\", \"ensure_all_started\")\npub fn start(app: a) -> b\n",
    0,
  )
  check(
    root,
    core_extension_import.rule,
    sdk <> "reach.gleam",
    "import albedo_ext_demo/feature",
    0,
  )
  check(
    root,
    process_registration.rule,
    sdk <> "names.gleam",
    "@external(erlang, \"erlang\", \"register\")\npub fn register(name: a, pid: b) -> Bool\n",
    1,
  )
  check(
    root,
    clock.rule,
    sdk <> "timing.gleam",
    "@external(erlang, \"os\", \"system_time\")\npub fn now() -> Int\n",
    1,
  )
  // `albedo_sdk/store` reads SQLite's error text once, so its edge holds in
  // the package and no other SDK module shares it.
  let decides =
    "import gleam/string\npub fn a(error: String) { string.contains(error, \"x\") }"
  check(root, text_decisions.rule, sdk <> "store.gleam", decides, 0)
  check(root, text_decisions.rule, sdk <> "storage.gleam", decides, 1)
}

fn text_and_tokens(root: String) -> Nil {
  let strings = "import gleam/string\n"
  check(
    root,
    text_decisions.rule,
    helper <> "src/albedo_demo/words.gleam",
    strings <> "pub fn a(error: String) { string.contains(error, \"x\") }",
    1,
  )
  // An edge is a module path, so a provider wire in a package keeps its
  // exemption, and the path it had before its package renamed it has none.
  check(
    root,
    text_decisions.rule,
    "packages/albedo_openai/src/albedo_openai/wire.gleam",
    strings <> "pub fn a(error: String) { string.contains(error, \"x\") }",
    0,
  )
  check(
    root,
    text_decisions.rule,
    "src/albedo/openai_api/wire.gleam",
    strings <> "pub fn a(error: String) { string.contains(error, \"x\") }",
    1,
  )
  check(
    root,
    token_estimates.rule,
    helper <> "src/albedo_demo/count.gleam",
    strings <> "pub fn a(text: String) { string.byte_size(text) / 4 }",
    1,
  )
  // The owner, a package module, keeps its figure.
  check(
    root,
    token_estimates.rule,
    "packages/albedo_model/src/albedo_model/size.gleam",
    strings <> "pub fn a(text: String) { string.byte_size(text) / 4 }",
    0,
  )
}

fn clock_and_duplicate_paths(root: String) -> Nil {
  // Unscaled process timers and raw os_system_ms reads are caught outside
  // albedo_clock across qualified, aliased, and unqualified uses, while
  // sleep_forever stays allowed.
  check(
    root,
    clock.rule,
    helper <> "src/albedo_demo/timers.gleam",
    "import albedo_clock\nimport albedo_clock as clk\nimport albedo_clock.{os_system_ms}\nimport gleam/erlang/process\nimport gleam/erlang/process as p\nimport gleam/erlang/process.{send_after, sleep, sleep_forever}\npub fn wait(s) { process.sleep(1) p.send_after(s, 1, Nil) sleep_forever() #(albedo_clock.os_system_ms, clk.os_system_ms) }",
    7,
  )
  // Unscaled boundary edges exempt process.sleep and process.send_after,
  // while still refusing albedo_clock.os_system_ms.
  check(
    root,
    clock.rule,
    "src/albedo/session.gleam",
    "import albedo_clock\nimport gleam/erlang/process\npub fn wait(s) { process.sleep(1) let _ = process.send_after(s, 1, Nil) albedo_clock.system_ms() }",
    0,
  )
  check(
    root,
    clock.rule,
    "src/albedo/session.gleam",
    "import albedo_clock\nimport gleam/erlang/process\npub fn wait() { process.sleep(1) albedo_clock.os_system_ms() }",
    1,
  )

  // Identical test and src sources must not hide a src/ finding behind test/.
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  check_twin(
    root,
    clock.rule,
    "apps/albedo/test/albedo/dup_clock_test.gleam",
    "apps/albedo/src/albedo/dup_clock.gleam",
    "import gleam/erlang/process\npub fn wait() { process.sleep(1) }",
    1,
  )
  check_twin(
    root,
    text_decisions.rule,
    "apps/albedo/test/albedo/dup_text_test.gleam",
    "apps/albedo/src/albedo/dup_text.gleam",
    "import gleam/string\npub fn check(error: String) { string.contains(error, \"x\") }",
    1,
  )
  check_twin(
    root,
    text_scalars.rule,
    "apps/albedo/test/albedo/dup_scalars_test.gleam",
    "apps/albedo/src/albedo/dup_scalars.gleam",
    "import gleam/string\npub fn cut(text: String) { string.slice(text, 0, 5) }",
    1,
  )
  check_twin(
    root,
    token_estimates.rule,
    "apps/albedo/test/albedo/dup_tokens_test.gleam",
    "apps/albedo/src/albedo/dup_tokens.gleam",
    "import gleam/string\npub fn count(text: String) { string.byte_size(text) / 4 }",
    1,
  )
}

fn check_twin(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  twin_path: String,
  src_path: String,
  source: String,
  count: Int,
) -> Nil {
  write(root, twin_path, source)
  check(root, make_rule, src_path, source, count)
  let assert Ok(_) = simplifile.delete(root <> "/" <> twin_path)
  Nil
}

/// The capability table comes from the SDK's source wherever it lives, and
/// missing metadata is an error rather than an empty table. The real SDK is
/// the package `albedo_sdk`; the same sources under albedo's `src/`, where
/// they lived before, give the same table.
fn capability_table_moves() -> Nil {
  let real =
    index.workspace_packages("../../")
    |> list.map(fn(package) { package <> "/src" })
    |> list.flat_map(fn(directory) {
      let assert Ok(paths) = simplifile.get_files("../../" <> directory)
      paths
    })
    |> list.filter_map(fn(path) {
      case string.ends_with(path, ".gleam"), simplifile.read(path) {
        True, Ok(text) -> Ok(#(string.drop_start(path, 6), text))
        _, _ -> Error(Nil)
      }
    })
  let capability = sdk <> "capability.gleam"
  let assert True = list.any(real, fn(file) { file.0 == capability })
  let unmoved =
    list.map(real, fn(file) {
      case string.starts_with(file.0, "packages/albedo_sdk/src/") {
        True -> #(
          string.drop_start(file.0, string.length("packages/albedo_sdk/")),
          file.1,
        )
        False -> file
      }
    })
  let assert Ok(table) = capability_table.load(real)
  let assert Ok(in_core) = capability_table.load(unmoved)
  let assert True =
    capability_table.Table(..in_core, sources: table.sources) == table
  let assert Error(_) =
    capability_table.load(list.filter(real, fn(file) { file.0 != capability }))
  let assert Error(_) =
    capability_table.load([#(capability, "pub const fields = []\n")])
  Nil
}

/// Check a source written at a path relative to the fixture root, then
/// remove it.
fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  write(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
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

fn write(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
