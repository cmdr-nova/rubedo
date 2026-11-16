//// The skills each session loaded: one row per skill name, kept until the
//// session is deleted. A session's catalog bounds how many names it can
//// load, so a session holds at most a few hundred rows.

import albedo/harness/sdk/skills/catalog
import albedo/harness/sdk/storage
import albedo_clock
import gleam/dynamic/decode
import gleam/json
import gleam/option
import sqlight

pub type Loaded {
  Loaded(load: catalog.Load, count: Int, first_at: Int, last_at: Int)
}

const schema =
  "
CREATE TABLE IF NOT EXISTS skill_loads (
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 name TEXT NOT NULL,
 scope TEXT NOT NULL,
 source TEXT NOT NULL,
 count INTEGER NOT NULL DEFAULT 1,
 first_at INTEGER NOT NULL,
 last_at INTEGER NOT NULL,
 PRIMARY KEY(session, name)
) WITHOUT ROWID;
"

/// The table skills keeps: each session's loaded skills.
pub const tables = ["skill_loads"]

pub fn initialise(handle: storage.Storage) -> Result(Nil, String) {
  storage.query(handle, storage.exec(_, schema))
}

/// Notes one load; loading a skill again counts it and keeps where the
/// newest load found it.
pub fn record(
  handle: storage.Storage,
  session: String,
  load: catalog.Load,
) -> Result(Nil, String) {
  let now = albedo_clock.system_seconds()
  storage.write(
    handle,
    "INSERT INTO skill_loads(session,name,scope,source,first_at,last_at) VALUES(?,?,?,?,?,?) ON CONFLICT(session,name) DO UPDATE SET count=count+1,scope=excluded.scope,source=excluded.source,last_at=excluded.last_at",
    [
      sqlight.text(session),
      sqlight.text(load.name),
      sqlight.text(catalog.scope_name(load.scope)),
      sqlight.text(load.source),
      sqlight.int(now),
      sqlight.int(now),
    ],
  )
}

/// The session's loaded skills in the order it first loaded them.
pub fn list(
  handle: storage.Storage,
  session: String,
) -> Result(List(Loaded), String) {
  storage.read(
    handle,
    "SELECT name,scope,source,count,first_at,last_at FROM skill_loads WHERE session=? ORDER BY first_at,name LIMIT 256",
    [sqlight.text(session)],
    {
      use name <- decode.field(0, decode.string)
      use scope <- decode.field(1, decode.string)
      use source <- decode.field(2, decode.string)
      use count <- decode.field(3, decode.int)
      use first_at <- decode.field(4, decode.int)
      use last_at <- decode.field(5, decode.int)
      decode.success(Loaded(
        catalog.Load(
          name,
          catalog.parse_scope(scope)
            |> option.from_result
            |> option.unwrap(catalog.User),
          source,
        ),
        count,
        first_at,
        last_at,
      ))
    },
  )
}

pub fn to_json(loaded: Loaded) -> json.Json {
  json.object([
    #("name", json.string(loaded.load.name)),
    #("scope", json.string(catalog.scope_name(loaded.load.scope))),
    #("source", json.string(loaded.load.source)),
    #("count", json.int(loaded.count)),
    #("first_loaded_at", json.int(loaded.first_at)),
    #("last_loaded_at", json.int(loaded.last_at)),
  ])
}
