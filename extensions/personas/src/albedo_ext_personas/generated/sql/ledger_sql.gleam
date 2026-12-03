import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_ext_personas/ledger/sql/archive.sql
pub fn archive(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE persona_heads SET archived = 1 WHERE workspace = :workspace AND id = :id",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(id)],
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/baseline.sql
pub type BaselineRow {
  BaselineRow(revision: Int, source: String)
}

/// Generated from src/albedo_ext_personas/ledger/sql/baseline.sql
pub fn baseline(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
) -> Result(List(BaselineRow), String) {
  albedo_sqlite.rows(
    "SELECT revision,source FROM persona_file_baselines WHERE workspace = :workspace AND id = :id",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(id)],
    expecting: {
      use revision <- decode.field(0, decode.int)
      use source <- decode.field(1, decode.string)
      decode.success(BaselineRow(revision:, source:))
    },
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/delete_workspace_baselines.sql
pub fn delete_workspace_baselines(
  db db: sqlight.Connection,
  workspace workspace: String,
  path path: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM persona_file_baselines WHERE (:workspace != '' AND workspace = :workspace) OR (:path != '' AND (workspace = :path OR (:path != '/' AND instr(workspace, :path || '/') = 1)))",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(path)],
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/delete_workspace_definitions.sql
pub fn delete_workspace_definitions(
  db db: sqlight.Connection,
  workspace workspace: String,
  path path: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM persona_definitions WHERE (:workspace != '' AND workspace = :workspace) OR (:path != '' AND (workspace = :path OR (:path != '/' AND instr(workspace, :path || '/') = 1)))",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(path)],
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/delete_workspace_heads.sql
pub fn delete_workspace_heads(
  db db: sqlight.Connection,
  workspace workspace: String,
  path path: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM persona_heads WHERE (:workspace != '' AND workspace = :workspace) OR (:path != '' AND (workspace = :path OR (:path != '/' AND instr(workspace, :path || '/') = 1)))",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(path)],
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/find_catalog_tables.sql
pub fn find_catalog_tables(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT CAST(name AS TEXT) AS name FROM sqlite_master WHERE type = 'table' AND name IN ('persona_definitions', 'persona_file_baselines', 'persona_heads')",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/get_exact.sql
pub fn get_exact(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT d.definition FROM persona_heads h JOIN persona_definitions d USING(workspace,id,revision) WHERE h.workspace = :workspace AND h.id = :id AND h.archived = 0",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/head.sql
pub type HeadRow {
  HeadRow(definition: String, archived: Int)
}

/// Generated from src/albedo_ext_personas/ledger/sql/head.sql
pub fn head(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
) -> Result(List(HeadRow), String) {
  albedo_sqlite.rows(
    "SELECT d.definition, h.archived FROM persona_heads h JOIN persona_definitions d USING(workspace,id,revision) WHERE h.workspace = :workspace AND h.id = :id",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(id)],
    expecting: {
      use definition <- decode.field(0, decode.string)
      use archived <- decode.field(1, decode.int)
      decode.success(HeadRow(definition:, archived:))
    },
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_personas/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS persona_definitions (\n  workspace TEXT NOT NULL,\n  id TEXT NOT NULL,\n  revision INTEGER NOT NULL,\n  definition TEXT NOT NULL,\n  metadata TEXT NOT NULL,\n  PRIMARY KEY(workspace, id, revision)\n);\nCREATE TABLE IF NOT EXISTS persona_file_baselines (\n  workspace TEXT NOT NULL,\n  id TEXT NOT NULL,\n  revision INTEGER NOT NULL,\n  source TEXT NOT NULL,\n  PRIMARY KEY(workspace,id)\n);\nCREATE TABLE IF NOT EXISTS persona_heads (\n  workspace TEXT NOT NULL,\n  id TEXT NOT NULL,\n  revision INTEGER NOT NULL,\n  archived INTEGER NOT NULL DEFAULT 0,\n  PRIMARY KEY(workspace, id)\n);\nINSERT OR IGNORE INTO persona_file_baselines(workspace,id,revision,source)\nSELECT h.workspace,h.id,h.revision,json_extract(d.definition, '$.source')\nFROM persona_heads h JOIN persona_definitions d USING(workspace,id,revision)\nWHERE json_type(d.definition, '$.includes') IS NULL;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/insert_definition.sql
pub fn insert_definition(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
  revision revision: Int,
  definition definition: String,
  metadata metadata: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO persona_definitions(workspace,id,revision,definition,metadata) VALUES(:workspace,:id,:revision,:definition,:metadata)",
    on: db,
    with: [
      sqlight.text(workspace),
      sqlight.text(id),
      sqlight.int(revision),
      sqlight.text(definition),
      sqlight.text(metadata),
    ],
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/list_metadata.sql
pub fn list_metadata(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT d.metadata FROM persona_heads h JOIN persona_definitions d USING(workspace,id,revision) WHERE h.archived = 0 AND ( h.workspace = :workspace OR ( h.workspace = '' AND NOT EXISTS ( SELECT 1 FROM persona_heads p WHERE p.workspace = :workspace AND p.id = h.id AND p.archived = 0 ) ) ) ORDER BY h.id LIMIT 201",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/set_baseline.sql
pub fn set_baseline(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
  revision revision: Int,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO persona_file_baselines(workspace,id,revision,source) VALUES(:workspace,:id,:revision,:source) ON CONFLICT(workspace,id) DO UPDATE SET revision=excluded.revision,source=excluded.source",
    on: db,
    with: [
      sqlight.text(workspace),
      sqlight.text(id),
      sqlight.int(revision),
      sqlight.text(source),
    ],
  )
}

/// Generated from src/albedo_ext_personas/ledger/sql/upsert_head.sql
pub fn upsert_head(
  db db: sqlight.Connection,
  workspace workspace: String,
  id id: String,
  revision revision: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO persona_heads(workspace,id,revision,archived) VALUES(:workspace,:id,:revision,0) ON CONFLICT(workspace,id) DO UPDATE SET revision=excluded.revision,archived=0",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(id), sqlight.int(revision)],
  )
}
