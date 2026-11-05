//// Session transfer between daemons: the source exports one consistent
//// snapshot as segments, the target stages and verifies them, inactive.
////
//// Nothing here starts a turn, a schedule, a hook or a bot: staged segments
//// are files under `$ALBEDO_HOME/transfers/<id>/`, and a transfer's receipt is
//// one `transfers` row per role. Each owner declares its tables and files
//// (`albedo/transfer`); this module never names an extension's table.

import albedo/clock
import albedo/daemon/store
import albedo/harness/protect
import albedo/transfer.{type Adapter, type Segment}
import albedo/transfer/codec
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Why a transfer step was refused: a stable code and words for a person.
pub type Refusal {
  Refusal(code: String, detail: String)
}

pub type Kind {
  Rows
  File
}

pub type Entry {
  Entry(kind: Kind, segment: Segment)
}

/// What a source exported: the sessions, the transcript position it reached
/// and every segment, in the order a target applies them.
pub type Manifest {
  Manifest(
    id: String,
    origin: String,
    root: String,
    workspace: String,
    sessions: List(String),
    watermark: Int,
    entries: List(Entry),
  )
}

/// A staged import: its state and how many bytes of each segment arrived.
pub type Status {
  Status(state: String, received: List(Int), bytes: Int)
}

/// Inactive staging older than this is removed.
const expiry_ms = 604_800_000

/// Concurrent inactive staging may not exceed this, beyond the first transfer.
const staging_quota = 4_294_967_296

const free_margin = 1_073_741_824

pub const schema =
  "CREATE TABLE IF NOT EXISTS transfers(id TEXT NOT NULL,role TEXT NOT NULL CHECK(role IN ('export','import')),intent TEXT NOT NULL,state TEXT NOT NULL,manifest TEXT NOT NULL,bytes INTEGER NOT NULL,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(id,role));"

pub fn initialise(ledger: store.Store, home: String) -> Result(Nil, String) {
  use _ <- result.try(store.query(ledger, store.exec(_, schema)))
  expire(ledger, home)
}

/// This home's identity, which a manifest names as its origin.
pub fn identity(home: String) -> Result(String, String) {
  daemon_identity(home)
}

fn directory(home: String, id: String, role: String) -> String {
  home <> "/transfers/" <> id <> "/" <> role
}

// ---- source ----------------------------------------------------------------

/// Exports `session` and its same-workspace descendants once per transfer id;
/// a repeat answers the same manifest. Every session must be at rest.
pub fn export(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  session: String,
) -> Result(Manifest, Refusal) {
  use _ <- result.try(valid_id(id))
  use prior <- result.try(receipt(ledger, id, "export"))
  case prior {
    Some(#(intent, _, manifest)) if intent == session ->
      decode_manifest(manifest)
    Some(_) ->
      Error(Refusal(
        "transfer_conflict",
        "this transfer id already exported another session",
      ))
    None -> {
      use origin <- result.try(native(daemon_identity(home)))
      let dir = directory(home, id, "export")
      use _ <- result.try(native(remove_tree(dir)))
      use _ <- result.try(native(ensure_dir(dir)))
      let exported =
        store.snapshot(ledger, fn(db) {
          use #(root, workspace, sessions) <- result.try(scope(db, session))
          use watermark <- result.try(watermark(db, sessions))
          let scope = transfer.Scope(home, sessions, workspace)
          use rows <- result.try(export_rows(db, adapters, scope, dir))
          use files <- result.try(export_files(
            adapters,
            scope,
            dir,
            list.length(rows),
          ))
          Ok(Manifest(
            id,
            origin,
            root,
            workspace,
            sessions,
            watermark,
            list.append(rows, files),
          ))
        })
      case exported {
        Error(refusal) -> {
          let _ = remove_tree(dir)
          Error(refusal)
        }
        Ok(manifest) -> {
          let now = clock.system_ms()
          use _ <- result.try(
            store.write(
              ledger,
              "INSERT INTO transfers(id,role,intent,state,manifest,bytes,created_at,updated_at) VALUES(?,'export',?,'exported',?,?,?,?)",
              [
                sqlight.text(id),
                sqlight.text(session),
                sqlight.text(encode_manifest(manifest)),
                sqlight.int(total_bytes(manifest)),
                sqlight.int(now),
                sqlight.int(now),
              ],
            )
            |> native,
          )
          Ok(manifest)
        }
      }
    }
  }
}

/// The manifest an export recorded, as the text a target is given.
pub fn exported(ledger: store.Store, id: String) -> Result(String, Refusal) {
  use prior <- result.try(receipt(ledger, id, "export"))
  case prior {
    Some(#(_, _, manifest)) -> Ok(manifest)
    None -> Error(not_found())
  }
}

/// At most one chunk of an exported segment, from `offset`.
pub fn export_chunk(
  ledger: store.Store,
  home: String,
  id: String,
  index: Int,
  offset: Int,
) -> Result(BitArray, Refusal) {
  use text <- result.try(exported(ledger, id))
  use manifest <- result.try(decode_manifest(text))
  use _ <- result.try(entry_at(manifest, index))
  codec.read_chunk(segment_path(home, id, "export", index, ".seg"), offset)
  |> native
}

fn scope(
  db: sqlight.Connection,
  session: String,
) -> Result(#(String, String, List(String)), Refusal) {
  use rows <- result.try(
    store.rows(
      db,
      "WITH RECURSIVE d(id) AS (SELECT id FROM sessions WHERE id=?1 UNION SELECT f.session FROM session_family f JOIN d ON f.parent=d.id JOIN sessions s ON s.id=f.session WHERE s.cwd=(SELECT cwd FROM sessions WHERE id=?1)) SELECT s.id,s.cwd,s.stage FROM d JOIN sessions s ON s.id=d.id ORDER BY s.id=?1 DESC,s.id",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use cwd <- decode.field(1, decode.string)
        use stage <- decode.field(2, decode.string)
        decode.success(#(id, cwd, stage))
      },
    )
    |> native,
  )
  case rows {
    [] -> Error(Refusal("session_not_found", "session not found"))
    [#(root, workspace, _), ..] ->
      case list.find(rows, fn(row) { row.2 != "idle" }) {
        Ok(#(busy, _, _)) ->
          Error(Refusal(
            "session_busy",
            "session " <> busy <> " is mid-turn; it moves once the turn ends",
          ))
        Error(_) -> Ok(#(root, workspace, list.map(rows, fn(row) { row.0 })))
      }
  }
}

fn watermark(
  db: sqlight.Connection,
  sessions: List(String),
) -> Result(Int, Refusal) {
  list.try_fold(sessions, 0, fn(highest, session) {
    store.one(
      db,
      "SELECT COALESCE(MAX(seq),0) FROM transcript WHERE session=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
      "transcript unavailable",
    )
    |> result.map(int.max(highest, _))
  })
  |> native
}

/// Every owner's tables, owners in order and each owner's tables as declared.
fn export_rows(
  db: sqlight.Connection,
  adapters: List(Adapter),
  scope: transfer.Scope,
  dir: String,
) -> Result(List(Entry), Refusal) {
  adapters
  |> list.flat_map(fn(adapter) {
    list.map(adapter.tables, fn(table) { #(adapter.name, table) })
  })
  |> list.index_map(fn(item, index) { #(index, item) })
  |> list.try_map(fn(indexed) {
    let #(index, #(owner, table)) = indexed
    let path = dir <> "/" <> int.to_string(index) <> ".seg"
    protect.guarded(fn() {
      use segment <- result.try(codec.export(
        table,
        owner,
        db,
        scope.sessions,
        scope.workspace,
        path,
        unbounded,
      ))
      private(path) |> result.replace(segment)
    })
    |> result.map(Entry(Rows, _))
    |> result.map_error(fn(reason) {
      Refusal("export_failed", owner <> "/" <> table.name <> ": " <> reason)
    })
  })
}

const unbounded = 9_223_372_036_854_775_807

fn export_files(
  adapters: List(Adapter),
  scope: transfer.Scope,
  dir: String,
  first: Int,
) -> Result(List(Entry), Refusal) {
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.files(scope)
      |> result.map(list.map(_, fn(file) { #(adapter.name, file) }))
      |> result.map_error(fn(reason) {
        Refusal("export_failed", adapter.name <> " files: " <> reason)
      })
    }),
  )
  owned
  |> list.flatten
  |> list.index_map(fn(item, index) { #(first + index, item) })
  |> list.try_map(fn(indexed) {
    let #(index, #(owner, file)) = indexed
    let target = dir <> "/" <> int.to_string(index) <> ".seg"
    let #(name, written) = case file {
      transfer.OnDisk(name, path) -> #(name, copy_file(path, target, unbounded))
      transfer.Contents(name, bytes) -> #(name, write_file(target, bytes))
    }
    case written {
      Ok(#(bytes, digest)) ->
        Ok(Entry(File, transfer.Segment(owner, name, 0, [], 0, bytes, digest)))
      Error(reason) ->
        Error(Refusal("export_failed", owner <> "/" <> name <> ": " <> reason))
    }
  })
}

// ---- target ----------------------------------------------------------------

/// Stages `manifest`, refusing what this daemon cannot take before any byte
/// arrives. A repeat with the same manifest answers the current status.
pub fn stage(
  ledger: store.Store,
  home: String,
  adapters: List(Adapter),
  id: String,
  text: String,
) -> Result(Status, Refusal) {
  use _ <- result.try(valid_id(id))
  use manifest <- result.try(decode_manifest(text))
  use <- bool.guard(
    manifest.id != id,
    Error(Refusal("invalid_manifest", "the manifest names another transfer")),
  )
  let intent = digest_text(text)
  use prior <- result.try(receipt(ledger, id, "import"))
  case prior {
    Some(#(prior_intent, _, _)) if prior_intent == intent ->
      status(ledger, home, id)
    Some(_) ->
      Error(Refusal(
        "transfer_conflict",
        "this transfer id already staged a different manifest",
      ))
    None -> {
      use _ <- result.try(
        list.try_each(manifest.entries, known(ledger, adapters, _)),
      )
      use _ <- result.try(absent(ledger, manifest.sessions))
      use _ <- result.try(expire(ledger, home) |> native)
      let bytes = total_bytes(manifest)
      use _ <- result.try(room(ledger, home, bytes))
      let dir = directory(home, id, "import")
      use _ <- result.try(native(remove_tree(dir)))
      use _ <- result.try(native(ensure_dir(dir)))
      let now = clock.system_ms()
      use _ <- result.try(
        store.write(
          ledger,
          "INSERT INTO transfers(id,role,intent,state,manifest,bytes,created_at,updated_at) VALUES(?,'import',?,'staging',?,?,?,?)",
          [
            sqlight.text(id),
            sqlight.text(intent),
            sqlight.text(text),
            sqlight.int(bytes),
            sqlight.int(now),
            sqlight.int(now),
          ],
        )
        |> native,
      )
      status(ledger, home, id)
    }
  }
}

/// The owner and version a segment names must be this daemon's, and its
/// table must have every column the source sent.
fn known(
  ledger: store.Store,
  adapters: List(Adapter),
  entry: Entry,
) -> Result(Nil, Refusal) {
  let segment = entry.segment
  use adapter <- result.try(
    list.find(adapters, fn(adapter) { adapter.name == segment.owner })
    |> result.replace_error(Refusal(
      "transfer_unsupported",
      "this daemon has no extension "
        <> segment.owner
        <> " to receive "
        <> segment.name,
    )),
  )
  case entry.kind {
    File -> Ok(Nil)
    Rows -> {
      use table <- result.try(
        list.find(adapter.tables, fn(table) { table.name == segment.name })
        |> result.replace_error(Refusal(
          "transfer_unsupported",
          "extension "
            <> segment.owner
            <> " here does not carry table "
            <> segment.name,
        )),
      )
      use <- bool.guard(
        table.version != segment.version,
        Error(Refusal(
          "transfer_version",
          "extension "
            <> segment.owner
            <> " sends "
            <> segment.name
            <> " version "
            <> int.to_string(segment.version)
            <> "; this daemon knows version "
            <> int.to_string(table.version),
        )),
      )
      use columns <- result.try(
        store.read(
          ledger,
          "SELECT name FROM pragma_table_info(?)",
          [sqlight.text(segment.name)],
          decode.field(0, decode.string, decode.success),
        )
        |> native,
      )
      case list.filter(segment.columns, fn(c) { !list.contains(columns, c) }) {
        [] -> Ok(Nil)
        missing ->
          Error(Refusal(
            "transfer_version",
            segment.owner
              <> "/"
              <> segment.name
              <> " here lacks "
              <> string.join(missing, ", "),
          ))
      }
    }
  }
}

fn absent(ledger: store.Store, sessions: List(String)) -> Result(Nil, Refusal) {
  list.try_each(sessions, fn(session) {
    case
      store.read(
        ledger,
        "SELECT 1 FROM sessions WHERE id=?",
        [sqlight.text(session)],
        decode.field(0, decode.int, decode.success),
      )
    {
      Ok([]) -> Ok(Nil)
      Ok(_) ->
        Error(Refusal(
          "session_exists",
          "session " <> session <> " already lives on this daemon",
        ))
      Error(reason) -> Error(Refusal("storage", reason))
    }
  })
}

/// Free space for the transfer with a margin, and the shared staging quota
/// when other inactive transfers are already staged.
fn room(ledger: store.Store, home: String, bytes: Int) -> Result(Nil, Refusal) {
  use staged <- result.try(
    store.read(
      ledger,
      "SELECT bytes FROM transfers WHERE role='import' AND state IN ('staging','ready')",
      [],
      decode.field(0, decode.int, decode.success),
    )
    |> native,
  )
  let others = int.sum(staged)
  use <- bool.guard(
    staged != [] && others + bytes > staging_quota,
    Error(Refusal(
      "transfer_quota",
      int.to_string(others)
        <> " bytes are already staged for other moves; this one needs "
        <> int.to_string(bytes)
        <> " more, past the "
        <> int.to_string(staging_quota)
        <> " byte limit for moves waiting together",
    )),
  )
  use free <- result.try(native(free_bytes(home)))
  let needed = bytes * 12 / 10 + free_margin
  case free >= needed {
    True -> Ok(Nil)
    False ->
      Error(Refusal(
        "transfer_space",
        "the move needs "
          <> int.to_string(needed)
          <> " free bytes here and "
          <> int.to_string(free)
          <> " are free",
      ))
  }
}

/// Writes one chunk of segment `index` at `offset`; repeating a chunk is fine.
pub fn receive(
  ledger: store.Store,
  home: String,
  id: String,
  index: Int,
  offset: Int,
  bytes: BitArray,
) -> Result(Status, Refusal) {
  use #(state, manifest) <- result.try(staged(ledger, id))
  use <- bool.guard(
    state != "staging",
    Error(Refusal("transfer_state", "the transfer is " <> state)),
  )
  use entry <- result.try(entry_at(manifest, index))
  use _ <- result.try(
    append_at(
      segment_path(home, id, "import", index, ".part"),
      offset,
      bytes,
      entry.segment.bytes,
    )
    |> result.map_error(Refusal("segment_conflict", _)),
  )
  status(ledger, home, id)
}

/// Verifies every segment and records the import ready, still inactive.
/// A segment that fails is dropped and named, to be sent again.
pub fn ready(
  ledger: store.Store,
  home: String,
  id: String,
) -> Result(Status, Refusal) {
  use #(state, manifest) <- result.try(staged(ledger, id))
  case state {
    "ready" -> status(ledger, home, id)
    "staging" -> {
      use _ <- result.try(
        manifest.entries
        |> list.index_map(fn(entry, index) { #(index, entry) })
        |> list.try_each(fn(indexed) { settle(home, id, indexed.0, indexed.1) }),
      )
      use _ <- result.try(
        store.write(
          ledger,
          "UPDATE transfers SET state='ready',updated_at=? WHERE id=? AND role='import' AND state='staging'",
          [sqlight.int(clock.system_ms()), sqlight.text(id)],
        )
        |> native,
      )
      status(ledger, home, id)
    }
    _ -> Error(Refusal("transfer_state", "the transfer is " <> state))
  }
}

fn settle(
  home: String,
  id: String,
  index: Int,
  entry: Entry,
) -> Result(Nil, Refusal) {
  let final = segment_path(home, id, "import", index, ".seg")
  let part = segment_path(home, id, "import", index, ".part")
  let segment = entry.segment
  let named =
    int.to_string(index) <> " (" <> segment.owner <> "/" <> segment.name <> ")"
  use <- bool.guard(is_regular(final), Ok(Nil))
  // An empty segment has no chunk to send, so nothing created its file.
  use _ <- result.try(case segment.bytes == 0 && !is_regular(part) {
    True -> write_file(part, <<>>) |> result.replace(Nil) |> native
    False -> Ok(Nil)
  })
  let have = file_size(part)
  use <- bool.guard(
    have != segment.bytes,
    Error(Refusal(
      "segment_incomplete",
      "segment "
        <> named
        <> " has "
        <> int.to_string(have)
        <> " of "
        <> int.to_string(segment.bytes)
        <> " bytes",
    )),
  )
  let checked = case entry.kind {
    Rows -> codec.verify(part, segment)
    File ->
      case digest(part) {
        Ok(found) if found == segment.digest -> Ok(Nil)
        Ok(_) -> Error("digest mismatch")
        Error(reason) -> Error(reason)
      }
  }
  case checked {
    Ok(_) -> rename(part, final) |> native
    Error(reason) -> {
      let _ = remove_tree(part)
      Error(Refusal(
        "segment_invalid",
        "segment " <> named <> ": " <> reason <> "; send it again",
      ))
    }
  }
}

pub fn status(
  ledger: store.Store,
  home: String,
  id: String,
) -> Result(Status, Refusal) {
  use #(state, manifest) <- result.try(staged(ledger, id))
  let received =
    list.index_map(manifest.entries, fn(entry, index) {
      case is_regular(segment_path(home, id, "import", index, ".seg")) {
        True -> entry.segment.bytes
        False -> file_size(segment_path(home, id, "import", index, ".part"))
      }
    })
  Ok(Status(state, received, total_bytes(manifest)))
}

fn staged(
  ledger: store.Store,
  id: String,
) -> Result(#(String, Manifest), Refusal) {
  use prior <- result.try(receipt(ledger, id, "import"))
  case prior {
    None -> Error(not_found())
    Some(#(_, state, text)) -> {
      use manifest <- result.try(decode_manifest(text))
      Ok(#(state, manifest))
    }
  }
}

/// Removes inactive transfers untouched for seven days, files then receipt.
fn expire(ledger: store.Store, home: String) -> Result(Nil, String) {
  let cutoff = clock.system_ms() - expiry_ms
  use stale <- result.try(
    store.read(
      ledger,
      "SELECT id,role FROM transfers WHERE state IN ('staging','ready','exported') AND updated_at<?",
      [sqlight.int(cutoff)],
      {
        use id <- decode.field(0, decode.string)
        use role <- decode.field(1, decode.string)
        decode.success(#(id, role))
      },
    ),
  )
  list.try_each(stale, fn(row) {
    use _ <- result.try(remove_tree(directory(home, row.0, row.1)))
    store.write(
      ledger,
      "DELETE FROM transfers WHERE id=? AND role=? AND updated_at<?",
      [sqlight.text(row.0), sqlight.text(row.1), sqlight.int(cutoff)],
    )
  })
}

// ---- shared ----------------------------------------------------------------

fn receipt(
  ledger: store.Store,
  id: String,
  role: String,
) -> Result(Option(#(String, String, String)), Refusal) {
  store.read(
    ledger,
    "SELECT intent,state,manifest FROM transfers WHERE id=? AND role=?",
    [sqlight.text(id), sqlight.text(role)],
    {
      use intent <- decode.field(0, decode.string)
      use state <- decode.field(1, decode.string)
      use manifest <- decode.field(2, decode.string)
      decode.success(#(intent, state, manifest))
    },
  )
  |> native
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

fn entry_at(manifest: Manifest, index: Int) -> Result(Entry, Refusal) {
  case index >= 0 {
    True -> list.drop(manifest.entries, index) |> list.first
    False -> Error(Nil)
  }
  |> result.replace_error(Refusal("segment_not_found", "no such segment"))
}

fn segment_path(
  home: String,
  id: String,
  role: String,
  index: Int,
  suffix: String,
) -> String {
  directory(home, id, role) <> "/" <> int.to_string(index) <> suffix
}

fn total_bytes(manifest: Manifest) -> Int {
  list.fold(manifest.entries, 0, fn(sum, entry) { sum + entry.segment.bytes })
}

/// Transfer ids are client-chosen; they name a directory, so only a uuid-like
/// spelling is taken.
fn valid_id(id: String) -> Result(Nil, Refusal) {
  let ok =
    string.byte_size(id) >= 8
    && string.byte_size(id) <= 64
    && list.all(string.to_graphemes(id), fn(c) {
      string.contains("0123456789abcdefABCDEF-", c)
    })
  case ok {
    True -> Ok(Nil)
    False -> Error(Refusal("invalid_request", "transfer id must be a uuid"))
  }
}

fn not_found() -> Refusal {
  Refusal("transfer_not_found", "no such transfer here")
}

fn native(result: Result(a, String)) -> Result(a, Refusal) {
  result.map_error(result, Refusal("storage", _))
}

fn digest_text(text: String) -> String {
  text
  |> bit_array.from_string
  |> crypto.hash(crypto.Sha256, _)
  |> bit_array.base16_encode
  |> string.lowercase
}

pub fn encode_manifest(manifest: Manifest) -> String {
  json.object([
    #("protocol", json.int(transfer.protocol)),
    #("id", json.string(manifest.id)),
    #("origin", json.string(manifest.origin)),
    #("root", json.string(manifest.root)),
    #("workspace", json.string(manifest.workspace)),
    #("sessions", json.array(manifest.sessions, json.string)),
    #("watermark", json.int(manifest.watermark)),
    #(
      "segments",
      json.array(manifest.entries, fn(entry) {
        let s = entry.segment
        json.object([
          #(
            "kind",
            json.string(case entry.kind {
              Rows -> "rows"
              File -> "file"
            }),
          ),
          #("owner", json.string(s.owner)),
          #("name", json.string(s.name)),
          #("version", json.int(s.version)),
          #("columns", json.array(s.columns, json.string)),
          #("rows", json.int(s.rows)),
          #("bytes", json.int(s.bytes)),
          #("digest", json.string(s.digest)),
        ])
      }),
    ),
  ])
  |> json.to_string
}

pub fn decode_manifest(text: String) -> Result(Manifest, Refusal) {
  let entry = {
    use kind <- decode.field("kind", decode.string)
    use owner <- decode.field("owner", decode.string)
    use name <- decode.field("name", decode.string)
    use version <- decode.field("version", decode.int)
    use columns <- decode.field("columns", decode.list(decode.string))
    use rows <- decode.field("rows", decode.int)
    use bytes <- decode.field("bytes", decode.int)
    use digest <- decode.field("digest", decode.string)
    let segment =
      transfer.Segment(owner, name, version, columns, rows, bytes, digest)
    case kind, bytes >= 0 {
      "rows", True -> decode.success(Entry(Rows, segment))
      "file", True -> decode.success(Entry(File, segment))
      _, _ -> decode.failure(Entry(File, segment), "segment")
    }
  }
  let manifest = {
    use protocol <- decode.field("protocol", decode.int)
    use id <- decode.field("id", decode.string)
    use origin <- decode.field("origin", decode.string)
    use root <- decode.field("root", decode.string)
    use workspace <- decode.field("workspace", decode.string)
    use sessions <- decode.field("sessions", decode.list(decode.string))
    use watermark <- decode.field("watermark", decode.int)
    use entries <- decode.field("segments", decode.list(entry))
    decode.success(#(
      protocol,
      Manifest(id, origin, root, workspace, sessions, watermark, entries),
    ))
  }
  case json.parse(text, manifest) {
    Ok(#(protocol, manifest)) if protocol == transfer.protocol -> Ok(manifest)
    Ok(#(protocol, _)) ->
      Error(Refusal(
        "transfer_version",
        "the source speaks transfer protocol "
          <> int.to_string(protocol)
          <> "; this daemon speaks "
          <> int.to_string(transfer.protocol),
      ))
    Error(_) ->
      Error(Refusal("invalid_manifest", "the manifest does not parse"))
  }
}

@external(erlang, "albedo_transfers", "identity")
fn daemon_identity(home: String) -> Result(String, String)

@external(erlang, "albedo_transfers", "copy_file")
fn copy_file(
  source: String,
  target: String,
  max_bytes: Int,
) -> Result(#(Int, String), String)

@external(erlang, "albedo_transfers", "write_file")
fn write_file(target: String, bytes: BitArray) -> Result(#(Int, String), String)

@external(erlang, "albedo_transfers", "digest")
fn digest(path: String) -> Result(String, String)

@external(erlang, "albedo_transfers", "append_at")
fn append_at(
  path: String,
  offset: Int,
  bytes: BitArray,
  limit: Int,
) -> Result(Int, String)

@external(erlang, "albedo_transfers", "file_size")
fn file_size(path: String) -> Int

@external(erlang, "albedo_transfers", "free_bytes")
fn free_bytes(path: String) -> Result(Int, String)

@external(erlang, "albedo_transfers", "remove_tree")
fn remove_tree(path: String) -> Result(Nil, String)

@external(erlang, "albedo_transfers", "ensure_dir")
fn ensure_dir(path: String) -> Result(Nil, String)

@external(erlang, "albedo_transfers", "rename")
fn rename(from: String, to: String) -> Result(Nil, String)

@external(erlang, "albedo_transfers", "private")
fn private(path: String) -> Result(Nil, String)

@external(erlang, "albedo_transfers", "is_regular")
fn is_regular(path: String) -> Bool
