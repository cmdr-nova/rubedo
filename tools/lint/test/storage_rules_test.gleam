//// Parses fixture extensions to check the storage handle and table
//// declaration rules: SQL text recognition, declared tables read from
//// `pub const tables`, `storage.new` refusal, and the shrink-only baseline.

import albedo_lint/index
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/table_ownership
import albedo_lint/storage_baseline
import argv
import glance
import gleam/int
import gleam/io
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

  // Quoted identifiers name tables in every SQLite quoting style.
  let assert ["sessions"] =
    table_ownership.tables_named("SELECT id FROM \"sessions\"")
  let assert ["sessions"] =
    table_ownership.tables_named("SELECT id FROM `sessions` WHERE 1")
  let assert ["sessions"] =
    table_ownership.tables_named("DELETE FROM [sessions] WHERE id = ?")
  let assert ["odd name"] =
    table_ownership.tables_named("UPDATE \"Odd Name\" SET a = 1")
  // Every source of a comma-separated FROM list, aliased or not.
  let assert ["own", "sessions"] =
    table_ownership.tables_named("SELECT * FROM own, sessions")
  let assert ["own", "sessions", "mail"] =
    table_ownership.tables_named(
      "SELECT * FROM own AS o, sessions s, \"mail\" WHERE o.id = s.id",
    )
  let assert ["sessions", "mail"] =
    table_ownership.tables_named(
      "SELECT * FROM (SELECT 1) AS a, sessions JOIN mail ON 1",
    )
  let assert ["json_each", "sessions"] =
    table_ownership.tables_named(
      "SELECT * FROM json_each(?) AS j, sessions WHERE 1",
    )
  // A statement may start with a comment, and a comment names nothing.
  let assert ["own"] = table_ownership.tables_named("/* x */ SELECT * FROM own")
  let assert ["own"] =
    table_ownership.tables_named(
      "-- from ghost\nSELECT * FROM own /* JOIN ghost */ -- , ghost",
    )
  let assert [] = table_ownership.tables_named("/* SELECT * FROM own */")
  // A string literal is text, not SQL.
  let assert ["own"] =
    table_ownership.tables_named("SELECT 'from ghost' FROM own")
  let assert ["own"] =
    table_ownership.tables_named(
      "SELECT 'it''s from ghost' FROM own WHERE a = 'join ghost'",
    )
  // Schema-qualified names name the table.
  let assert ["items", "sessions"] =
    table_ownership.tables_named(
      "SELECT * FROM main.items JOIN \"main\".\"sessions\" ON 1",
    )
  let assert ["items"] =
    table_ownership.tables_named("INSERT OR REPLACE INTO temp.items VALUES (1)")
  // Comparisons and upserts are not table keywords.
  let assert ["own"] =
    table_ownership.tables_named(
      "SELECT * FROM own WHERE a IS NOT DISTINCT FROM b",
    )
  let assert ["own"] =
    table_ownership.tables_named(
      "INSERT INTO own(id) VALUES (?) ON CONFLICT(id) DO UPDATE SET id = 1",
    )

  // A common table expression is local to its WITH clause's statement.
  let assert ["sessions"] =
    table_ownership.tables_named("SELECT * FROM sessions AS (s)")
  let assert [] =
    table_ownership.tables_named(
      "WITH recent(id) AS (SELECT 1) SELECT * FROM recent",
    )
  let assert ["own"] =
    table_ownership.tables_named(
      "WITH RECURSIVE a AS (SELECT 1), b(x, y) AS MATERIALIZED (SELECT * FROM own) SELECT * FROM a JOIN b ON 1",
    )
  let assert ["recent"] =
    table_ownership.tables_named(
      "WITH recent AS (SELECT 1) SELECT * FROM recent; SELECT * FROM recent",
    )
  let assert ["recent"] =
    table_ownership.tables_named("SELECT x AS (y) FROM recent")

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
  // Only the host grants a handle a feature owner, and only a public
  // feature module declares its owner.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s, o) { storage.grant(s, [o]) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage.{owned_by}\npub fn owner() { owned_by(\"rolling\", []) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "rolling/strategy.gleam",
    "import albedo/harness/sdk/storage\npub const tables = [\"rolling_compaction_state\"]\npub fn owner() { storage.owned_by(\"rolling\", tables) }",
    0,
  )
  check(
    root,
    extension_raw_store.rule,
    "rolling/strategy.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s) { storage.grant(s, []) }",
    1,
  )
  check_at(
    root,
    extension_raw_store.rule,
    "src/albedo/harness/sdk/history.gleam",
    "import albedo/harness/sdk/store\nimport albedo/harness/sdk/storage\npub fn go(s) { storage.new(s, \"\", []) }",
    0,
  )
  // A baselined module may keep its import, and must drop its entry once
  // the import is gone. These fixtures take a module from the baseline, so
  // they follow it as extensions leave it.
  case storage_baseline.raw_store_imports {
    [path, ..] -> {
      check_at(
        root,
        extension_raw_store.rule,
        path,
        "import albedo/harness/sdk/store\npub fn go(s: store.Store) { s }",
        0,
      )
      check_at(root, extension_raw_store.rule, path, "pub fn go(s) { s }", 1)
    }
    [] -> Nil
  }
  // The same for a baselined undeclared table: each entry the module no
  // longer names is reported.
  case storage_baseline.undeclared_tables {
    [#(path, _), ..] -> {
      let tables =
        list.filter_map(storage_baseline.undeclared_tables, fn(entry) {
          case entry.0 == path {
            True -> Ok(entry.1)
            False -> Error(Nil)
          }
        })
      check_at(
        root,
        table_ownership.rule,
        path,
        "pub fn read(db) { store.rows(db, \"SELECT * FROM "
          <> string.join(tables, ", ")
          <> "\", [], d) }",
        0,
      )
      check_at(
        root,
        table_ownership.rule,
        path,
        "pub fn read(db) { store.rows(db, \"SELECT 1\", [], d) }",
        list.length(tables),
      )
    }
    [] -> Nil
  }

  // Identical files are each checked as their own extension's module, and
  // a finding they share is reported once.
  let shared =
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM alpha_items\", [], d) }"
  check_with(
    root,
    table_ownership.rule,
    [#("src/albedo/harness/extensions/gamma/copy.gleam", shared)],
    "src/albedo/harness/extensions/alpha/copy.gleam",
    shared,
    1,
  )
  let ghost =
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM \\\"ghost\\\"\", [], d) }"
  check_with(
    root,
    table_ownership.rule,
    [#("src/albedo/harness/extensions/alpha/twin.gleam", ghost)],
    "src/albedo/harness/extensions/alpha/copy.gleam",
    ghost,
    1,
  )
  // Another extension's created table, however it is quoted, and not when
  // only a string literal mentions it.
  let schema = #(
    "src/albedo/harness/extensions/alpha/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS alpha_items(id)\"",
  )
  check_with(
    root,
    table_ownership.rule,
    [schema],
    "src/albedo/daemon/reads.gleam",
    "pub fn read(db) { store.rows(db, \"SELECT * FROM sessions, [alpha_items]\", [], d) }",
    1,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema],
    "src/albedo/daemon/reads.gleam",
    "pub fn read(db) { store.rows(db, \"SELECT 'from alpha_items' FROM sessions -- join alpha_items\", [], d) }",
    0,
  )
  // A quoted, comma-listed, or commented table is still checked.
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"/* x */ SELECT * FROM alpha_items, `beta_things`\", [], d) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT 'from ghost' FROM alpha_items\", [], d) }",
    0,
  )

  // Baseline entries whose module is gone are reported once, on sdk/storage.
  let bare = root <> "/bare"
  let assert Ok(_) = simplifile.create_directory_all(bare)
  check_at(
    bare,
    table_ownership.rule,
    index.baseline_anchor,
    "pub const a = 1",
    {
      list.map(storage_baseline.undeclared_tables, fn(entry) { entry.0 })
      |> list.unique
      |> list.length
    },
  )
  check_at(
    bare,
    extension_raw_store.rule,
    index.baseline_anchor,
    "pub const a = 1",
    list.length(storage_baseline.raw_store_imports),
  )
  // Other modules do not repeat them.
  check_at(
    bare,
    table_ownership.rule,
    "src/albedo/daemon/other.gleam",
    "pub const b = 1",
    0,
  )
  let complete = root <> "/complete"
  list.append(
    storage_baseline.raw_store_imports,
    list.map(storage_baseline.undeclared_tables, fn(entry) { entry.0 }),
  )
  |> list.unique
  |> list.each(fn(path) { write(complete, path, "// " <> path) })
  check_at(
    complete,
    table_ownership.rule,
    index.baseline_anchor,
    "pub const a = 1",
    0,
  )
  check_at(
    complete,
    extension_raw_store.rule,
    index.baseline_anchor,
    "pub const a = 1",
    0,
  )
}

/// Check a source after writing other files beside it, then remove them.
fn check_with(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  others: List(#(String, String)),
  path: String,
  source: String,
  count: Int,
) {
  list.each(others, fn(other) { write(root, other.0, other.1) })
  check_at(root, make_rule, path, source, count)
  list.each(others, fn(other) {
    let assert Ok(_) = simplifile.delete(root <> "/" <> other.0)
  })
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  Nil
}

fn write(root: String, path: String, source: String) {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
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
  write(root, path, source)
  let indexed = index.build(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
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
