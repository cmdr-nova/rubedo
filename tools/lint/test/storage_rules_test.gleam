//// Parses fixture extensions to check the storage handle and table
//// declaration rules: SQL text recognition, declared tables read from
//// `pub const tables`, core reads declared in `pub const reads`,
//// and the refusal of host-only `sdk/storage` functions such as `storage.new`
//// and `storage.ledger`.

import albedo_lint/index
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/table_ownership
import albedo_lint/sql.{Read, Write}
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

  // A statement writes the target of INSERT, REPLACE, UPDATE, DELETE, and
  // CREATE, ALTER, or DROP TABLE, and reads every other source.
  let assert [#("own", Write), #("sessions", Read)] =
    sql.statement_uses(
      "INSERT OR REPLACE INTO own(id) SELECT id FROM sessions WHERE 1",
    )
  let assert [#("sessions", Write), #("own", Read)] =
    sql.statement_uses(
      "DELETE FROM sessions WHERE id IN (SELECT session FROM own)",
    )
  let assert [#("sessions", Write), #("mail", Read)] =
    sql.statement_uses(
      "UPDATE OR IGNORE main.sessions SET a = 1 WHERE EXISTS (SELECT 1 FROM mail)",
    )
  let assert [#("sessions", Write)] =
    sql.statement_uses("REPLACE INTO \"sessions\" VALUES (1)")
  let assert [#("sessions", Write)] =
    sql.statement_uses("ALTER TABLE sessions ADD COLUMN a TEXT")
  let assert [#("sessions", Write)] =
    sql.statement_uses("DROP TABLE IF EXISTS sessions")
  let assert [#("own", Write), #("sessions", Read)] =
    sql.statement_uses(
      "CREATE TABLE IF NOT EXISTS own AS SELECT * FROM sessions JOIN sessions ON 1",
    )
  let assert [#("own", Read), #("sessions", Read)] =
    sql.statement_uses(
      "SELECT * FROM own WHERE NOT EXISTS (SELECT 1 FROM sessions)",
    )
  // A WITH name hides only an unqualified read: never a write target or a
  // schema-qualified table.
  let assert [#("sessions", Write)] =
    sql.statement_uses("WITH sessions AS (SELECT 1) DELETE FROM main.sessions")
  let assert [#("sessions", Write)] =
    sql.statement_uses(
      "WITH sessions AS (SELECT 1) INSERT INTO sessions SELECT * FROM sessions",
    )
  let assert [#("sessions", Read)] =
    sql.statement_uses(
      "WITH sessions AS (SELECT 1) SELECT * FROM main.sessions",
    )
  let assert [] =
    sql.statement_uses("WITH sessions AS (SELECT 1) SELECT * FROM sessions")
  // SQLite reads a single-quoted string where a table belongs as its name.
  let assert [#("sessions", Write)] =
    sql.statement_uses("DELETE FROM 'sessions' WHERE id = 'x'")
  let assert [#("sessions", Write)] =
    sql.statement_uses("UPDATE 'Sessions' SET a = 'from ghost'")
  let assert [#("sessions", Write)] =
    sql.statement_uses("REPLACE INTO 'sessions' VALUES ('into ghost')")
  let assert [#("x", Write), #("y", Read)] =
    sql.statement_uses("INSERT INTO 'x' SELECT * FROM 'y' JOIN 'main'.'y' ON 1")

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
  // An extension reads the core tables it declares in `reads`, and writes
  // them only through typed core or SDK operations.
  check(
    root,
    table_ownership.rule,
    "delta/extension.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS delta_items(id)\"\npub const tables = [\"delta_items\"]\npub const reads = [\"sessions\", \"session_family\"]",
    0,
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM delta_items JOIN sessions ON 1 WHERE EXISTS (SELECT 1 FROM session_family)\", [], d) }\npub fn copy(db) { storage.run(db, \"INSERT INTO delta_items SELECT id FROM sessions\", []) }",
    0,
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn add(db) { storage.run(db, \"INSERT INTO sessions(id) VALUES (?)\", []) }\npub fn drop(db) { storage.run(db, \"DELETE FROM session_family WHERE child = ?\", []) }\npub fn set(db) { storage.run(db, \"UPDATE sessions SET a = 1\", []) }",
    3,
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn clean(db, s) { storage.forget_session(db, [\"sessions\"], s) }\npub fn grow(db) { storage.add_columns(db, \"session_family\", []) }\npub fn drop(db) { storage.exec(db, \"DROP TABLE sessions\") }",
    3,
  )
  // A WITH name or a quoted name does not hide a write to a core read.
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn go(db) { storage.run(db, \"WITH sessions AS (SELECT 1) DELETE FROM main.sessions\", []) }\npub fn drop(db) { storage.run(db, \"DELETE FROM 'session_family'\", []) }",
    2,
  )
  // The storage helpers name tables under any name they are imported as.
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "import albedo/harness/sdk/storage.{add_columns as grow, forget_session as forget}\npub fn g(db) { grow(db, \"sessions\", []) }\npub fn f(db, s) { forget(db, [\"session_family\"], s) }",
    2,
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "import albedo/harness/sdk/storage as s\npub fn g(db) { s.add_columns(db, \"sessions\", []) }",
    1,
  )
  // A core read does not declare a core table the extension does not list.
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM mail\", [], d) }",
    1,
  )
  // `reads` names only core tables: not another extension's, nor its own.
  check_with(
    root,
    table_ownership.rule,
    [schema_of("alpha", "alpha_items")],
    "src/albedo/harness/extensions/delta/extension.gleam",
    "pub const reads = [\"alpha_items\", \"sessions\"]",
    1,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema_of("delta", "delta_items")],
    "src/albedo/harness/extensions/delta/extension.gleam",
    "pub const tables = [\"delta_items\"]\npub const reads = [\"delta_items\"]",
    1,
  )
  // `tables` lists only tables the extension creates, so it never makes a
  // core table writable, and no table is in both lists.
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo/harness/extensions/delta/extension.gleam",
    "pub const tables = [\"sessions\"]\npub const reads = [\"sessions\"]",
    2,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema_of("alpha", "alpha_items")],
    "src/albedo/harness/extensions/delta/extension.gleam",
    "pub const tables = [\"alpha_items\"]",
    1,
  )
  // An extension directory shares its declarations, so any of its modules
  // may create a table another declares.
  check_with(
    root,
    table_ownership.rule,
    [schema_of("delta", "delta_items")],
    "src/albedo/harness/extensions/delta/extension.gleam",
    "pub const tables = [\"delta_items\"]",
    0,
  )
  // The links extension declares the core links schema it initialises.
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo/harness/extensions/links/ledger.gleam",
    "pub const tables = [\"workspace_links\"]",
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
    1,
  )
  // The shared store does not leak through the handle, under an alias, as
  // a function reference, or imported unqualified.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage as scoped\nimport albedo/harness/sdk/storage.{ledger}\npub fn go(s) { list.map(s, scoped.ledger) }",
    2,
  )
  // Only the host builds a host handle or sets a handle's capabilities.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s, store) { #(storage.host(store), storage.declare(s, [])) }",
    2,
  )
  // The SDK readers that take a raw connection read any session's data
  // with no handle to check, so extension code may not use them, under any
  // alias, imported unqualified, or as a value. Their handle-taking
  // neighbours stay open.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/history as conversation\nimport albedo/harness/kernel/journal\npub fn go(s, db) { storage.snapshot(s, fn(db) { #(conversation.snapshot_in(db, \"b\"), journal.traces_in(db, [\"b/cell\"])) }) }",
    2,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/request_history.{last_turn_in}\nimport albedo/harness/sdk/family\npub fn go(db, ids) { #(last_turn_in, list.map(ids, family.member_in(db, _))) }",
    2,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/history\nimport albedo/harness/kernel/journal\npub fn go(db, s) { #(history.read_info(db, \"b\"), journal.session_hashes(db, \"b\"), history.get(s, \"b\")) }",
    2,
  )
  // Only the host binds a handle to a session: rebinding one would let it
  // read another session's history as its own.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s) { storage.bind(s, \"other\") }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "rolling/strategy.gleam",
    "import albedo/harness/sdk/storage\npub fn go(s) { storage.ledger(s) }",
    1,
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
  // There is no baseline: every extension module is checked, nested ones
  // included, for a raw store import and for each core table it reads
  // without declaring.
  check(
    root,
    extension_raw_store.rule,
    "alpha/migrations/revision.gleam",
    "import albedo/harness/sdk/store\npub fn go(db) { store.add_columns(db, \"alpha_items\", []) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ingest.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT 1 FROM mail WHERE id=?1 UNION ALL SELECT 1 FROM transfer_occurrences WHERE key=?1\", [], d) }",
    2,
  )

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
}

/// A module of `extension` whose schema creates `table`.
fn schema_of(extension: String, table: String) -> #(String, String) {
  #(
    "src/albedo/harness/extensions/" <> extension <> "/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS " <> table <> "(id)\"",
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
