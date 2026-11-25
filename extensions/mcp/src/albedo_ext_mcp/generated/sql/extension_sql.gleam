import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_mcp/extension/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_mcp/extension/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS mcp_catalogues(server TEXT PRIMARY KEY,fingerprint TEXT NOT NULL,catalogue BLOB NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_mcp/extension/sql/save_catalogue.sql
pub fn save_catalogue(
  db db: sqlight.Connection,
  server server: Option(String),
  fingerprint fingerprint: String,
  catalogue catalogue: BitArray,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR REPLACE INTO mcp_catalogues(server,fingerprint,catalogue) VALUES(@server,@fingerprint,@catalogue)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, server),
      sqlight.text(fingerprint),
      sqlight.blob(catalogue),
    ],
  )
}

/// Generated from src/albedo_ext_mcp/extension/sql/saved_catalogue.sql
pub fn saved_catalogue(
  db db: sqlight.Connection,
  server server: String,
  fingerprint fingerprint: String,
) -> Result(List(BitArray), String) {
  albedo_sqlite.rows(
    "SELECT catalogue FROM mcp_catalogues WHERE server=@server AND fingerprint=@fingerprint",
    on: db,
    with: [sqlight.text(server), sqlight.text(fingerprint)],
    expecting: decode.field(0, decode.bit_array, decode.success),
  )
}
