//// Parses fixture extensions to check the storage handle and table
//// declaration rules: SQL text recognition, declared tables read from
//// `pub const tables`, `storage.new` refusal, and the shrink-only baseline.

import albedo_lint/index
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/table_ownership
import argv
import glance
import gleam/list
import gleam/string
import glinter/rule
import simplifile

pub fn main() {
  let assert [root] = argv.load().arguments

  // SQL text: common table expressions, trigger `UPDATE OF`, and prose.
  let assert ["items", "other"] =
    table_ownership.tables_named(
      "WITH recent AS (SELECT id FROM items) SELECT * FROM recent JOIN other ON 1",
    )
  let assert ["link_revision_clock"] =
    table_ownership.tables_named(
      "CREATE TRIGGER t AFTER UPDATE OF grp ON workspace_links BEGIN UPDATE link_revision_clock SET value=1; END",
    )
  let assert [] = table_ownership.tables_named("could not read from disk")
  // A foreign key links to a core table without using it.
  let assert ["alpha_items"] =
    table_ownership.tables_named(
      "CREATE TABLE alpha_items(session TEXT REFERENCES sessions(id))",
    )
  let assert ["items"] =
    table_ownership.tables_named("CREATE TABLE IF NOT EXISTS items(id)")

  let alpha = root <> "/src/albedo/harness/extensions/alpha"
  let assert Ok(_) = simplifile.create_directory_all(alpha)
  let assert Ok(_) =
    simplifile.write(
      alpha <> "/extension.gleam",
      "pub const tables: List(String) = [\"alpha_items\", \"alpha_notes\"]",
    )
  let indexed = index.build(root)
  let assert ["alpha_items", "alpha_notes"] =
    index.declared_by(indexed, "alpha")
  let assert [] = index.declared_by(indexed, "beta")

  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM alpha_items JOIN beta_things ON 1\", [], d) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db, x) { storage.rows(db, \"SELECT a FROM \" <> \"alpha_items WHERE \" <> x, [], d) }",
    0,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db, x) { storage.rows(db, \"SELECT a FROM \" <> x <> \" JOIN ghost ON 1\", [], d) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "const schema = \"CREATE TABLE IF NOT EXISTS alpha_items(id); CREATE TABLE IF NOT EXISTS alpha_extra(id);\"",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn clean(db, s) { storage.forget_session(db, [\"alpha_notes\", \"other\"], s) }\npub fn grow(db) { storage.add_columns(db, \"ghost\", []) }",
    2,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT name FROM sqlite_master; SELECT value FROM json_each(?)\", [], d) }\npub fn say() { \"we could not read from the ledger\" }",
    0,
  )
  // Core code is not limited to an extension's declarations.
  check_at(
    root,
    table_ownership.rule,
    "src/albedo/daemon/reads.gleam",
    "pub fn read(db) { store.rows(db, \"SELECT * FROM sessions\", [], d) }",
    0,
  )

  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/store\npub fn go(s: store.Store) { s }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s) { storage.ledger(s) }",
    0,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s) { storage.new(s, \"beta\", [\"beta_things\"]) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage as scoped\nimport albedo/harness/sdk/storage.{new}\npub fn go(s) { scoped.new(s, \"beta\", []) }",
    2,
  )
  check_at(
    root,
    extension_raw_store.rule,
    "src/albedo/harness/sdk/history.gleam",
    "import albedo/harness/sdk/store\nimport albedo/harness/sdk/storage\npub fn go(s) { storage.new(s, \"\", []) }",
    0,
  )
  // A baselined module may keep its import, and must drop its entry once
  // the import is gone.
  check(
    root,
    extension_raw_store.rule,
    "work/ledger.gleam",
    "import albedo/harness/sdk/store\npub fn go(s: store.Store) { s }",
    0,
  )
  check(
    root,
    extension_raw_store.rule,
    "work/ledger.gleam",
    "pub fn go(s) { s }",
    1,
  )
  // The same for a baselined undeclared table.
  check(
    root,
    table_ownership.rule,
    "work/ledger.gleam",
    "pub fn read(db) { store.rows(db, \"SELECT * FROM work\", [], d) }",
    0,
  )
  check(
    root,
    table_ownership.rule,
    "work/ledger.gleam",
    "pub fn read(db) { store.rows(db, \"SELECT 1\", [], d) }",
    1,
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
  let indexed = index.build(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let assert True = list.length(errors) == count
}
