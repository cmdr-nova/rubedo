import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_sdk/extension/sql/acquire_effective_grant.sql
pub fn acquire_effective_grant(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
  enabled enabled: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_effective_extension_grants(session,name,token,default_enabled) SELECT @session,@name,COALESCE( (SELECT token FROM session_extension_grants WHERE session=@session AND name=@name),lower(hex(randomblob(16))) ),@enabled WHERE COALESCE((SELECT enabled FROM session_extensions WHERE session=@session AND name=@name),@enabled)=1 ON CONFLICT(session,name) DO UPDATE SET default_enabled=excluded.default_enabled WHERE default_enabled<>excluded.default_enabled",
    on: db,
    with: [sqlight.text(session), sqlight.text(name), sqlight.int(enabled)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/acquire_grant.sql
pub fn acquire_grant(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO session_extension_grants(session,name,token) SELECT session,name,lower(hex(randomblob(16))) FROM session_extensions WHERE session=@session AND name=@name AND enabled=1",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/add_defaults.sql
pub fn add_defaults(
  db db: sqlight.Connection,
  names names: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO extension_defaults(name) SELECT value FROM json_each(@names)",
    on: db,
    with: [sqlight.text(names)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/create_session_extensions.sql
pub fn create_session_extensions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/extension/sql/create_session_extensions.sql",
      "CREATE TABLE IF NOT EXISTS session_extensions (\n  session TEXT NOT NULL,\n  name TEXT NOT NULL,\n  enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),\n  PRIMARY KEY(session,name)\n);\n\n-- A consumer binds to one uninterrupted explicit opt-in. The token is\n-- allocated on first use and disappears in the transaction that revokes it.\nCREATE TABLE IF NOT EXISTS session_extension_grants (\n  session TEXT NOT NULL,\n  name TEXT NOT NULL,\n  token TEXT NOT NULL,\n  PRIMARY KEY (session, name),\n  FOREIGN KEY (session, name) REFERENCES session_extensions(session, name)\n    ON DELETE CASCADE ON UPDATE CASCADE\n);\nCREATE TRIGGER IF NOT EXISTS session_extension_revoke\nAFTER UPDATE OF enabled ON session_extensions WHEN NEW.enabled=0\nBEGIN\n  DELETE FROM session_extension_grants WHERE session=NEW.session AND name=NEW.name;\nEND;\n\n-- Preserve delivery across equivalent explicit and inherited choices. The\n-- last observed default determines what removing an override means.\nCREATE TABLE IF NOT EXISTS session_effective_extension_grants (\n  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n  name TEXT NOT NULL,\n  token TEXT NOT NULL,\n  default_enabled INTEGER NOT NULL CHECK(default_enabled IN (0,1)),\n  PRIMARY KEY (session,name)\n);\nCREATE INDEX IF NOT EXISTS effective_extension_default ON session_effective_extension_grants(name,default_enabled);\nCREATE TRIGGER IF NOT EXISTS effective_extension_disable_insert\nAFTER INSERT ON session_extensions WHEN NEW.enabled=0\nBEGIN\n  DELETE FROM session_effective_extension_grants WHERE session=NEW.session AND name=NEW.name;\nEND;\nCREATE TRIGGER IF NOT EXISTS effective_extension_disable_update\nAFTER UPDATE OF enabled ON session_extensions WHEN NEW.enabled=0\nBEGIN\n  DELETE FROM session_effective_extension_grants WHERE session=NEW.session AND name=NEW.name;\nEND;\nCREATE TRIGGER IF NOT EXISTS effective_extension_inherit\nAFTER DELETE ON session_extensions\nBEGIN\n  DELETE FROM session_effective_extension_grants WHERE session=OLD.session AND name=OLD.name AND default_enabled=0;\nEND;\nCREATE TRIGGER IF NOT EXISTS effective_extension_default_off\nAFTER UPDATE OF default_enabled ON session_effective_extension_grants\nWHEN NEW.default_enabled=0 AND NOT EXISTS (\n  SELECT 1 FROM session_extensions WHERE session=NEW.session AND name=NEW.name AND enabled=1\n)\nBEGIN\n  DELETE FROM session_effective_extension_grants WHERE session=NEW.session AND name=NEW.name;\nEND;\n\n-- The extensions enabled for sessions that make no choice of their own, as\n-- the daemon last published them from extensions.json under the settings\n-- lock. A writer transaction reads the global default here, never from the\n-- settings file, so a default change commits in order with deliveries.\nCREATE TABLE IF NOT EXISTS extension_defaults (name TEXT PRIMARY KEY) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/extension/sql/default_changed.sql
pub fn default_changed(
  db db: sqlight.Connection,
  name name: String,
  enabled enabled: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT EXISTS(SELECT 1 FROM session_effective_extension_grants WHERE name=@name AND default_enabled=1-@enabled) AS changed",
    on: db,
    with: [sqlight.text(name), sqlight.int(enabled)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/default_enabled.sql
pub fn default_enabled(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS( SELECT 1 FROM extension_defaults WHERE name=@name ) AS INTEGER) AS enabled",
    on: db,
    with: [sqlight.text(name)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/defaults_differ.sql
pub fn defaults_differ(
  db db: sqlight.Connection,
  names names: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST( EXISTS(SELECT value FROM json_each(@names) EXCEPT SELECT name FROM extension_defaults) OR EXISTS(SELECT name FROM extension_defaults EXCEPT SELECT value FROM json_each(@names)) AS INTEGER) AS differ",
    on: db,
    with: [sqlight.text(names)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/delete_former_session_choices.sql
pub fn delete_former_session_choices(
  db db: sqlight.Connection,
  former former: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_extensions WHERE name = @former",
    on: db,
    with: [sqlight.text(former)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/drop_defaults.sql
pub fn drop_defaults(
  db db: sqlight.Connection,
  names names: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM extension_defaults WHERE name NOT IN (SELECT value FROM json_each(@names))",
    on: db,
    with: [sqlight.text(names)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/effective_grant.sql
pub fn effective_grant(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
  enabled enabled: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT token FROM session_effective_extension_grants g WHERE session=@session AND name=@name AND COALESCE( (SELECT c.enabled FROM session_extensions c WHERE c.session=g.session AND c.name=g.name),@enabled )=1 UNION ALL SELECT token FROM session_extension_grants WHERE session=@session AND name=@name AND NOT EXISTS (SELECT 1 FROM session_effective_extension_grants WHERE session=@session AND name=@name)",
    on: db,
    with: [sqlight.text(session), sqlight.text(name), sqlight.int(enabled)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/effective_grant_names.sql
pub fn effective_grant_names(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "WITH RECURSIVE names(name) AS ( SELECT MIN(name) FROM session_effective_extension_grants UNION ALL SELECT (SELECT MIN(g.name) FROM session_effective_extension_grants g WHERE g.name>names.name) FROM names WHERE name IS NOT NULL ) SELECT COALESCE(name,'') AS name FROM names WHERE name IS NOT NULL",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/grant.sql
pub fn grant(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT token FROM session_extension_grants WHERE session=@session AND name=@name",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/reconcile_default.sql
pub fn reconcile_default(
  db db: sqlight.Connection,
  enabled enabled: Int,
  name name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE session_effective_extension_grants SET default_enabled=@enabled WHERE name=@name AND default_enabled<>@enabled",
    on: db,
    with: [sqlight.int(enabled), sqlight.text(name)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/rename_session_choices.sql
pub fn rename_session_choices(
  db db: sqlight.Connection,
  new_name new_name: String,
  former former: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE OR IGNORE session_extensions SET name = @new_name WHERE name = @former RETURNING session",
    on: db,
    with: [sqlight.text(new_name), sqlight.text(former)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/session_allows.sql
pub fn session_allows(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(NOT EXISTS( SELECT 1 FROM session_extensions WHERE session=@session AND name=@name AND enabled=0 ) AS INTEGER) AS allowed",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_sdk/extension/sql/session_override.sql
pub fn session_override(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT enabled FROM session_extensions WHERE session=@session AND name=@name",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
