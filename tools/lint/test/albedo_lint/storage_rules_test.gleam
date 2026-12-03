//// Parses fixture extensions to check the storage handle and table
//// declaration rules: SQL text recognition, declared tables read from
//// `pub const tables`, SQL that names a core table, and the refusal of host-only `sdk/storage` functions such as `storage.new`
//// and `storage.ledger`.

import albedo_lint/index
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/table_ownership
import albedo_lint/sql.{Drop, Read, Write}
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
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) {
  let assert Ok(_) = simplifile.create_directory_all(root)
  // The index reads a workspace package's sources once it has a manifest.
  write(
    root,
    "packages/albedo_rolling/gleam.toml",
    "name = \"albedo_rolling\"\n",
  )
  write(
    root,
    "packages/albedo_models_dev/gleam.toml",
    "name = \"albedo_models_dev\"\n",
  )

  let sql_root = root <> "/query-sources"
  write(
    sql_root,
    "src/albedo_ext_alpha/ledger/sql/schema.sql",
    "CREATE TABLE alpha_private (id INTEGER);",
  )
  write(
    sql_root,
    "src/albedo_ext_alpha/ledger.gleam",
    "pub const tables = [\"alpha_private\"]",
  )
  write(
    sql_root,
    "src/albedo_ext_alpha/ledger/sql/read.sql",
    "SELECT * FROM alpha_private;",
  )
  let wrong_owner = "src/albedo_ext_beta/ledger/sql/read.sql"
  write(sql_root, wrong_owner, "SELECT * FROM alpha_private;")
  let retired = "src/albedo_ext_rolling/migrations/observation/sql/"
  write(
    sql_root,
    retired <> "drop.sql",
    "DROP TABLE IF EXISTS rolling_compaction_observation;",
  )
  write(
    sql_root,
    retired <> "read.sql",
    "SELECT * FROM rolling_compaction_observation;",
  )
  index.scoped(sql_root, fn(index) {
    let errors = table_ownership.sql_source_errors(index)
    assert !list.any(errors, fn(finding) { finding.0 == retired <> "drop.sql" })
    assert list.any(errors, fn(finding) { finding.0 == retired <> "read.sql" })

    assert list.any(errors, fn(finding) {
      finding.0 == wrong_owner
      && rule.error_message(finding.1)
      == "alpha_private belongs to the alpha extension"
    })
    assert !list.any(errors, fn(finding) {
      finding.0 == "src/albedo_ext_alpha/ledger/sql/read.sql"
    })
  })

  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/storage/probe.gleam",
    "pub fn controls() { [\"commit;\", \"-- done\\ncommit\", \"vacuum into 'backup'\", \"vacuum into ?\", \"/* backup */ vacuum\", \"savepoint inner\", \"-- done\\nrelease inner\", \"release savepoint inner\"] }",
    8,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/storage/probe.gleam",
    "pub fn labels() { [\"commit\", \"vacuum\", \"vacuum cleaner\", \"release notes\", \"release the lock after the request\"] }",
    0,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/storage/probe.gleam",
    "pub fn load() { \"SELECT id FROM sessions\" }",
    1,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/storage/probe.gleam",
    "import albedo_sqlite as db\nimport albedo_sqlite.{run_native as raw}\npub fn raw_script() { db.exec }\npub fn raw_run() { raw }",
    2,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/storage/probe.gleam",
    "import albedo_sqlite/schema\nimport albedo_sqlite/statement.{prepare as raw_prepare}\npub fn raw_alter() { schema.add_columns }\npub fn raw_statement() { raw_prepare }",
    2,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/generated/sql/probe.gleam",
    "import albedo_sqlite\npub fn load(db) { albedo_sqlite.exec(\"PRAGMA query_only=ON\", db) }",
    0,
  )

  // SQL text: common table expressions, trigger `UPDATE OF`, and prose.
  let assert [#("items", Read), #("other", Read)] =
    sql.statement_uses(
      "WITH recent AS (SELECT id FROM items) SELECT * FROM recent JOIN other ON 1",
    )
  let assert [#("workspace_links", Write), #("link_revision_clock", Write)] =
    sql.statement_uses(
      "CREATE TRIGGER t AFTER UPDATE OF grp ON workspace_links BEGIN UPDATE link_revision_clock SET value=1; END",
    )
  let assert [#("sessions", Write)] =
    sql.statement_uses("BEGIN; DELETE FROM sessions; COMMIT;")
  let assert [#("sessions", Write)] =
    sql.statement_uses("CREATE INDEX IF NOT EXISTS main.begin ON sessions(id)")
  let assert [#("sessions", Write)] =
    sql.statement_uses(
      "CREATE TRIGGER begin AFTER INSERT ON sessions BEGIN SELECT 1; END;",
    )
  let assert [] = sql.statement_uses("could not read from disk")
  // A foreign key links to a core table without using it.
  let assert [#("alpha_items", Write)] =
    sql.statement_uses(
      "CREATE TABLE alpha_items(session TEXT REFERENCES sessions(id))",
    )
  let assert [#("items", Write)] =
    sql.statement_uses("CREATE TABLE IF NOT EXISTS items(id)")

  // Quoted identifiers name tables in every SQLite quoting style.
  let assert [#("sessions", Read)] =
    sql.statement_uses("SELECT id FROM \"sessions\"")
  let assert [#("sessions", Read)] =
    sql.statement_uses("SELECT id FROM `sessions` WHERE 1")
  let assert [#("sessions", Write)] =
    sql.statement_uses("DELETE FROM [sessions] WHERE id = ?")
  let assert [#("odd name", Write)] =
    sql.statement_uses("UPDATE \"Odd Name\" SET a = 1")
  // Every source of a comma-separated FROM list, aliased or not.
  let assert [#("own", Read), #("sessions", Read)] =
    sql.statement_uses("SELECT * FROM own, sessions")
  let assert [#("own", Read), #("sessions", Read), #("mail", Read)] =
    sql.statement_uses(
      "SELECT * FROM own AS o, sessions s, \"mail\" WHERE o.id = s.id",
    )
  let assert [#("sessions", Read), #("mail", Read)] =
    sql.statement_uses("SELECT * FROM (SELECT 1) AS a, sessions JOIN mail ON 1")
  let assert [#("json_each", Read), #("sessions", Read)] =
    sql.statement_uses("SELECT * FROM json_each(?) AS j, sessions WHERE 1")
  // A statement may start with a comment, and a comment names nothing.
  let assert [#("own", Read)] = sql.statement_uses("/* x */ SELECT * FROM own")
  let assert [#("own", Read)] =
    sql.statement_uses(
      "-- from ghost\nSELECT * FROM own /* JOIN ghost */ -- , ghost",
    )
  let assert [] = sql.statement_uses("/* SELECT * FROM own */")
  // A string literal is text, not SQL.
  let assert [#("own", Read)] =
    sql.statement_uses("SELECT 'from ghost' FROM own")
  let assert [#("own", Read)] =
    sql.statement_uses(
      "SELECT 'it''s from ghost' FROM own WHERE a = 'join ghost'",
    )
  // Schema-qualified names name the table.
  let assert [#("items", Read), #("sessions", Read)] =
    sql.statement_uses(
      "SELECT * FROM main.items JOIN \"main\".\"sessions\" ON 1",
    )
  let assert [#("items", Write)] =
    sql.statement_uses("INSERT OR REPLACE INTO temp.items VALUES (1)")
  // Comparisons and upserts are not table keywords.
  let assert [#("own", Read)] =
    sql.statement_uses("SELECT * FROM own WHERE a IS NOT DISTINCT FROM b")
  let assert [#("own", Write)] =
    sql.statement_uses(
      "INSERT INTO own(id) VALUES (?) ON CONFLICT(id) DO UPDATE SET id = 1",
    )

  // A common table expression is local to its WITH clause's statement.
  let assert [#("sessions", Read)] =
    sql.statement_uses("SELECT * FROM sessions AS (s)")
  let assert [] =
    sql.statement_uses("WITH recent(id) AS (SELECT 1) SELECT * FROM recent")
  let assert [#("own", Read)] =
    sql.statement_uses(
      "WITH RECURSIVE a AS (SELECT 1), b(x, y) AS MATERIALIZED (SELECT * FROM own) SELECT * FROM a JOIN b ON 1",
    )
  let assert [#("recent", Read)] =
    sql.statement_uses(
      "WITH recent AS (SELECT 1) SELECT * FROM recent; SELECT * FROM recent",
    )
  let assert [#("recent", Read)] =
    sql.statement_uses("SELECT x AS (y) FROM recent")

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
  let assert [#("sessions", Drop)] =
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

  let alpha = root <> "/src/albedo_ext_alpha"
  let assert Ok(_) = simplifile.create_directory_all(alpha)
  let assert Ok(_) =
    simplifile.write(
      alpha <> "/extension.gleam",
      "pub const tables: List(String) = [\"alpha_items\", \"alpha_notes\"]",
    )
  use indexed <- index.scoped(root)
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
    "pub fn clean(db, s) { storage.run(db, \"DELETE FROM alpha_notes; DELETE FROM other\", []) }\npub fn grow(db) { storage.exec(db, \"ALTER TABLE ghost ADD COLUMN added TEXT\") }",
    2,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT name FROM sqlite_master; SELECT value FROM json_each(?)\", [], d) }\npub fn say() { \"we could not read from the ledger\" }",
    0,
  )
  // An extension's SQL names no core table, to read it or to write it: it
  // reaches core tables through typed core or SDK operations.
  check(
    root,
    table_ownership.rule,
    "delta/extension.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS delta_items(id)\"\npub const tables = [\"delta_items\"]",
    0,
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM delta_items JOIN sessions ON 1 WHERE EXISTS (SELECT 1 FROM session_family)\", [], d) }\npub fn copy(db) { storage.run(db, \"INSERT INTO delta_items SELECT id FROM sessions\", []) }",
    3,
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
    "pub fn clean(db, s) { storage.run(db, \"DELETE FROM sessions\", []) }\npub fn grow(db) { storage.exec(db, \"ALTER TABLE session_family ADD COLUMN added TEXT\") }\npub fn drop(db) { storage.exec(db, \"DROP TABLE sessions\") }",
    3,
  )
  // A WITH name or a quoted name does not hide a core table.
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn go(db) { storage.run(db, \"WITH sessions AS (SELECT 1) DELETE FROM main.sessions\", []) }\npub fn drop(db) { storage.run(db, \"DELETE FROM 'session_family'\", []) }",
    2,
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM mail\", [], d) }",
    1,
  )
  // `tables` lists only tables the extension creates, so it never makes a
  // core table one the extension's SQL may name.
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"sessions\"]",
    1,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema_of("alpha", "alpha_items")],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"alpha_items\"]",
    1,
  )
  // An extension directory shares its declarations, so any of its modules
  // may create a table another declares.
  check_with(
    root,
    table_ownership.rule,
    [schema_of("delta", "delta_items")],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"delta_items\"]",
    0,
  )
  // The links extension declares the adopted workspace_links schema it
  // initialises via links.create_in, while other extensions cannot declare it
  // without creating it.
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo_ext_links/ledger.gleam",
    "pub const tables = [\"workspace_links\"]",
    0,
  )
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"workspace_links\"]",
    1,
  )

  // Core code is not limited to an extension's declarations.
  check_at(
    root,
    table_ownership.rule,
    "src/albedo/session/reads.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM sessions\", [], d) }",
    0,
  )

  // SQL in an SDK module names no table core creates, to read it or to
  // write it, a virtual table included: it calls core's operations instead.
  let core = #(
    "src/albedo/session/ledger.gleam",
    "const schema = \"CREATE TABLE IF NOT EXISTS core_rows(id); CREATE VIRTUAL TABLE core_text USING fts5(t)\"",
  )
  check_with(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM core_rows JOIN core_text ON 1\", [], d) }",
    2,
  )
  check_with(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "pub fn clean(db, s) { sqlite.run(db, \"DELETE FROM core_rows\", []) }\npub fn g(db) { sqlite.exec(db, \"ALTER TABLE core_rows ADD COLUMN added TEXT\") }\npub fn set(db) { sqlite.run(db, \"UPDATE core_rows SET a = 1\", []) }",
    3,
  )
  // Core's schema is found however it is spelled: a quoted name, a line
  // break after TABLE, a schema prefix, or a TEMP table.
  let spelled = #(
    "src/albedo/session/spelled.gleam",
    "const a = \"CREATE TABLE \\\"quoted_rows\\\"(id)\"\nconst b = \"create table\nbroken_rows (id)\"\nconst c = \"CREATE TEMP TABLE IF NOT EXISTS main.prefixed_rows(id)\"",
  )
  check_with(
    root,
    table_ownership.rule,
    [spelled],
    "src/albedo_sdk/rows.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM quoted_rows JOIN broken_rows ON 1 JOIN prefixed_rows ON 1\", [], d) }",
    3,
  )
  // A table name kept in a string constant is read through the chain.
  check_with(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "const table = \"core_rows\"\npub fn read(db) { sqlite.rows(db, \"SELECT * FROM \" <> table, [], d) }",
    1,
  )
  // A constant built from another constant is read as well.
  check_with(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "const table = \"core_rows\"\nconst from = \"FROM \" <> table\npub fn again(db) { sqlite.rows(db, \"SELECT * \" <> from, [], d) }",
    1,
  )
  // The check follows the SDK's module names into a workspace package.
  check_with(
    root,
    table_ownership.rule,
    [core, #("packages/albedo_sdk/gleam.toml", "name = \"albedo_sdk\"\n")],
    "packages/albedo_sdk/src/albedo_sdk/rows.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM core_rows\", [], d) }",
    1,
  )
  // The SDK's own tables, tables only a test creates, and a core table's
  // name in text that is not SQL stay open to it.
  check_with(
    root,
    table_ownership.rule,
    [
      core,
      #(
        "test/daemon/rows_test.gleam",
        "const schema = \"CREATE TABLE test_rows(id)\"",
      ),
    ],
    "src/albedo_sdk/rows.gleam",
    "const schema = \"CREATE TABLE IF NOT EXISTS sdk_rows(id)\"\npub fn read(db) { sqlite.rows(db, \"SELECT * FROM sdk_rows JOIN test_rows ON 1\", [], d) }\npub fn name() { \"core_rows\" }",
    0,
  )

  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/store\npub fn go(s: store.Store) { s }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.ledger(s) }",
    1,
  )
  // The shared store does not leak through the handle, under an alias, as
  // a function reference, or imported unqualified.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage as scoped\nimport albedo_sdk/storage.{ledger}\npub fn go(s) { list.map(s, scoped.ledger) }",
    2,
  )
  // Only the host builds a host handle or sets a handle's capabilities.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s, store) { #(storage.host(store), storage.declare(s, [])) }",
    2,
  )
  // The operations over core's tables run without the SDK's capability
  // checks, so only the host and the SDK reach them.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage.{core as tables}\npub fn go(s) { tables(s).family.member }",
    1,
  )
  // The SDK readers that take a raw connection read any session's data
  // with no handle to check, so extension code may not use them, under any
  // alias, imported unqualified, or as a value. Their handle-taking
  // neighbours stay open.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/images as imgs\npub fn go(s, db) { storage.snapshot(s, fn(db) { imgs.read_in(s, db, \"h\") }) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/images.{store_images}\nimport albedo_sdk/request_history\npub fn go(db, s) { #(store_images, request_history.last_turn(s, \"b\")) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/history\nimport albedo_sdk/follow\nimport albedo_sdk/images\npub fn go(db, s) { #(follow.apply, images.insert, history.get(s, \"b\")) }",
    2,
  )
  // Internal and generated SDK modules and host-only SDK entry points stay
  // blocked in extension code.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/core_tables\nimport albedo_sdk/extension/grants\nimport albedo_sdk/oauth_flows\nimport albedo_sdk/generated/sql/links_sql\npub fn go(a, b, c, d) { #(a, b, c, d) }",
    4,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/extension\nimport albedo_sdk/extension.{gate_host}\nimport albedo_sdk/peers\nimport albedo_sdk/host_resources\nimport albedo_sdk/migration\nimport albedo_sdk/credential_store\nimport albedo_sdk/settings_store\nimport albedo_sdk/storage\npub fn go() { #(extension.transfers, peers.start, host_resources.install, migration.back_up, credential_store.migrate, settings_store.recover, storage.require_host) }",
    8,
  )
  // Only the host binds a handle to a session: rebinding one would let it
  // read another session's history as its own.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.bind(s, \"other\") }",
    1,
  )
  check_at(
    root,
    extension_raw_store.rule,
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.ledger(s) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.new(s, \"beta\", [\"beta_things\"]) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage as scoped\nimport albedo_sdk/storage.{new}\npub fn go(s) { scoped.new(s, \"beta\", []) }",
    2,
  )
  // Only the host grants a handle a feature owner, and only a shared
  // library declares the owner of its tables.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s, o) { storage.grant(s, [o]) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage.{owned_by}\npub fn owner() { owned_by(\"rolling\", []) }",
    1,
  )
  let owner =
    "import albedo_sdk/storage\npub const tables = [\"rolling_compaction_state\"]\npub fn owner() { storage.owned_by(\"rolling\", tables) }"
  check_at(
    root,
    extension_raw_store.rule,
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    owner,
    0,
  )
  check(root, extension_raw_store.rule, "rolling/strategy.gleam", owner, 1)
  check_at(
    root,
    extension_raw_store.rule,
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.grant(s, []) }",
    1,
  )
  check_at(
    root,
    extension_raw_store.rule,
    "src/albedo_sdk/history.gleam",
    "import albedo_sdk/store\nimport albedo_sdk/storage\npub fn go(s) { storage.new(s, \"\", []) }",
    0,
  )
  // There is no baseline: every extension module is checked, nested ones
  // included, for a raw store import and for each core table its SQL
  // names.
  check(
    root,
    extension_raw_store.rule,
    "alpha/migrations/revision.gleam",
    "import albedo_sdk/store\npub fn go(ledger, run) { store.query(ledger, run) }",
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
    [#("src/albedo_ext_gamma/copy.gleam", shared)],
    "src/albedo_ext_alpha/copy.gleam",
    shared,
    1,
  )
  let ghost =
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM \\\"ghost\\\"\", [], d) }"
  check_with(
    root,
    table_ownership.rule,
    [#("src/albedo_ext_alpha/twin.gleam", ghost)],
    "src/albedo_ext_alpha/copy.gleam",
    ghost,
    1,
  )
  // Another extension's created table, however it is quoted, and not when
  // only a string literal mentions it.
  let schema = #(
    "src/albedo_ext_alpha/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS alpha_items(id)\"",
  )
  check_with(
    root,
    table_ownership.rule,
    [schema],
    "src/albedo/session/reads.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM sessions, [alpha_items]\", [], d) }",
    1,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema],
    "src/albedo/session/reads.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT 'from alpha_items' FROM sessions -- join alpha_items\", [], d) }",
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

  // A shared library's tables belong to the extension directory
  // `layout.library_tables` names for it: that directory's SQL and the
  // library's own may name them, any other extension's may not, and a
  // library may name no other table.
  let library = #(
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    "pub const tables = [\"rolling_compaction_state\"]\npub fn initialise(db) { storage.exec(db, \"CREATE TABLE IF NOT EXISTS rolling_compaction_state(id); SELECT * FROM rolling_compaction_state\") }",
  )
  check_at(root, table_ownership.rule, library.0, library.1, 0)
  check_at(
    root,
    table_ownership.rule,
    library.0,
    library.1
      <> "\npub fn read(db) { storage.rows(db, \"SELECT * FROM sessions\", [], d) }",
    1,
  )
  let clean =
    "import albedo_sdk/storage\npub fn clean(db, s) { storage.run(db, \"DELETE FROM rolling_compaction_state\", []) }"
  check_with(
    root,
    table_ownership.rule,
    [library],
    "src/albedo_ext_rolling/extension.gleam",
    clean,
    0,
  )
  check_with(
    root,
    table_ownership.rule,
    [library],
    "src/albedo_ext_snapcompact/extension.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM rolling_compaction_state\", [], d) }",
    2,
  )
  // A library that owns no tables names none, and creates no core table.
  check_at(
    root,
    table_ownership.rule,
    "packages/albedo_models_dev/src/albedo_models_dev.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM models\", [], d) }",
    1,
  )
}

/// A module of `extension` whose schema creates `table`.
fn schema_of(extension: String, table: String) -> #(String, String) {
  #(
    "src/albedo_ext_" <> extension <> "/schema.gleam",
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
  check_at(root, make_rule, "src/albedo_ext_" <> relative, source, count)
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
  use indexed <- index.scoped(root)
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
