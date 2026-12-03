//// Paging Discord media through `rpc.media_chunk_at` and `rpc.media_at`.
////
//// Defects: requesting without bounded `max_bytes`, returning or accepting a
//// page larger than `media_page_bytes`, wrong chunk slicing or `next_offset`
//// alignment across pages, allowing negative offsets to hit the bot, or
//// joining pages whose total exceeds the 20 MiB cap.

import albedo_ext_discord/extension
import albedo_ext_discord/ledger
import albedo_ext_discord/manager
import albedo_ext_discord/media_refs
import albedo_ext_discord/port
import albedo_ext_discord/rpc
import albedo_property
import albedo_sdk/core_tables
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/mail
import albedo_sdk/session_info.{Standing}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set
import gleam/string
import qcheck
import sqlight

const cap = rpc.media_page_bytes

const session = "rpc-media-session"

type MediaCall {
  MediaCall(offset: Int, max_bytes: Int)
}

type ServerMessage {
  SetFile(bytes: BitArray)
  SetHandler(handler: fn(Int, Int) -> Result(Dynamic, String))
  TakeCalls(reply: Subject(List(MediaCall)))
  Ask(offset: Int, max_bytes: Int, reply: Subject(Result(Dynamic, String)))
}

type ServerState {
  ServerState(
    handler: fn(Int, Int) -> Result(Dynamic, String),
    calls: List(MediaCall),
  )
}

fn slice_handler(bytes: BitArray) -> fn(Int, Int) -> Result(Dynamic, String) {
  let total = bit_array.byte_size(bytes)
  fn(offset, max_bytes) {
    case offset < 0 {
      True -> Error("offset must be nonnegative")
      False ->
        case offset > 0 && offset > total {
          True -> Error("offset is past the end of that discord file")
          False -> {
            let remaining = total - offset
            let count = int.min(remaining, max_bytes)
            let chunk =
              bit_array.slice(bytes, offset, count) |> result.unwrap(<<>>)
            let end = offset + count
            let next_offset = case end < total {
              True -> Some(end)
              False -> None
            }
            Ok(media_json(chunk, next_offset))
          }
        }
    }
  }
}

fn media_json(chunk: BitArray, next_offset: Option(Int)) -> Dynamic {
  let payload =
    json.object([
      #("data", json.string(bit_array.base64_encode(chunk, True))),
      #("next_offset", json.nullable(next_offset, json.int)),
    ])
  let assert Ok(dyn) = json.parse(json.to_string(payload), decode.dynamic)
  dyn
}

fn start_server() -> Subject(ServerMessage) {
  let assert Ok(started) =
    actor.new(ServerState(slice_handler(<<>>), []))
    |> actor.on_message(fn(state, msg) {
      case msg {
        SetFile(bytes) -> actor.continue(ServerState(slice_handler(bytes), []))
        SetHandler(handler) -> actor.continue(ServerState(handler, []))
        TakeCalls(reply) -> {
          process.send(reply, list.reverse(state.calls))
          actor.continue(ServerState(..state, calls: []))
        }
        Ask(offset, max_bytes, reply) -> {
          let calls = [MediaCall(offset, max_bytes), ..state.calls]
          process.send(reply, state.handler(offset, max_bytes))
          actor.continue(ServerState(..state, calls:))
        }
      }
    })
    |> actor.start
  started.data
}

fn noop_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(True) },
    post_in: fn(_, _) { Ok(True) },
    post_image_event_in: fn(_, _) { Ok(True) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn test_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: fn(_, _) { Error("unused") },
      summaries: fn(_, _) { Error("unused") },
      find: fn(_, _) { Error("unused") },
      all: fn(_) { Error("unused") },
      occupied: fn(_, _) { Error("unused") },
      standing: fn(_, _) { Ok(Some(Standing(importing: False, moved: False))) },
      importing: fn(_, _) { Ok(set.new()) },
      info: fn(_, _) { Error("unused") },
      listing: fn(_, _, _, _) { Error("unused") },
      acp_marker: fn(_, _) { Error("unused") },
      context_use: fn(_, _) { Error("unused") },
      prompts_metadata: fn(_, _) { Error("unused") },
      prompt_snapshot: fn(_, _) { Error("unused") },
      assistant_name: fn(_, _) { Error("unused") },
      agent_snapshots: fn(_, _) { Error("unused") },
      counts_by_cwd: fn(_, _) { Error("unused") },
      in_origins: fn(_, _) { Error("unused") },
    ),
    family: core_tables.Family(
      member: fn(_, _) { Error("unused") },
      children: fn(_, _) { Error("unused") },
      named: fn(_, _, _) { Error("unused") },
      address: fn(_, _) { Error("unused") },
      remote: fn(_, _, _) { Error("unused") },
      started_by: fn(_, _) { Error("unused") },
      role: fn(_, _) { Error("unused") },
      set_role: fn(_, _, _) { Error("unused") },
      verifier: fn(_, _) { Error("unused") },
      set_verifier: fn(_, _, _) { Error("unused") },
      peer_closed: fn(_, _) { Error("unused") },
    ),
    transcript: core_tables.Transcript(
      snapshot: fn(_, _) { Error("unused") },
      source_stats: fn(_, _, _) { Error("unused") },
      latest_user_seq: fn(_, _, _, _) { Error("unused") },
      rows_before: fn(_, _, _) { Error("unused") },
      seqs: fn(_, _, _, _) { Error("unused") },
      span: fn(_, _, _) { Error("unused") },
      image_fits: fn(_, _, _, _) { Error("unused") },
      sources: fn(_, _, _, _, _) { Error("unused") },
      conversation_page: fn(_, _, _, _) { Error("unused") },
      user_payload: fn(_, _, _) { Error("unused") },
      uploads: fn(_, _, _, _) { Error("unused") },
      newest: fn(_, _, _) { Error("unused") },
      bounds: fn(_, _) { Error("unused") },
      window: fn(_, _) { Error("unused") },
      candidates: fn(_, _, _) { Error("unused") },
    ),
    mail: core_tables.Mail(
      statuses: fn(_, _) { Error("unused") },
      queued: fn(_, _) { Error("unused") },
      filed: fn(_, _, _, _, _) { Error("unused") },
      unfiled_recipients: fn(_, _) { Error("unused") },
      file: fn(_, _, _) { Error("unused") },
      requested: fn(_, _) { Error("unused") },
      open_counts: fn(_, _) { Error("unused") },
    ),
    images: core_tables.Images(
      payload: fn(_, _) { Error("unused") },
      insert: fn(_, _) { Ok(Nil) },
    ),
    requests: core_tables.Requests(
      last_turn: fn(_, _) { Error("unused") },
      outputs: fn(_, _, _) { Error("unused") },
    ),
    transfers: core_tables.Transfers(occurrence: fn(_, _, _, _) {
      Error("unused")
    }),
  )
}

fn with_fixture(
  run: fn(manager.Manager, storage.Storage, String, Subject(ServerMessage)) ->
    Nil,
) -> Nil {
  let home = "/tmp/albedo-discord-rpc-" <> mail.new_id()
  let _ = make_dir(home)
  let inbox = noop_inbox()
  let assert Ok(ledger_store) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(
          albedo_sqlite.run(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY)",
            on: conn,
            with: [],
          ),
        )
        use _ <- result.try(extension_sql.create_session_extensions(conn))
        grants.publish_in(conn, ["discord"])
      },
      test_tables(),
    )
  let db = storage.new(ledger_store, "discord", ledger.tables)
  let db = storage.declare(db, extension.uses)
  let assert Ok(Nil) = ledger.initialise(db, inbox)
  let assert Ok(_) =
    store.writing(ledger_store, fn(conn) {
      albedo_sqlite.run("INSERT INTO sessions(id) VALUES(?)", on: conn, with: [
        sqlight.text(session),
      ])
    })
  let assert Ok(_) =
    ledger.create_at(
      db,
      home,
      session,
      "bot",
      "MTIzNDU2Nzg5MDEyMzQ1Njc.X.Y",
      "100000000000000001",
    )
  let server = start_server()
  let ready = process.new_subject()
  let opener: port.Opener = fn(_env, on_line) {
    let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
    process.send(ready, on_line)
    let call = fn(fields: List(#(String, json.Json)), _timeout: Int) {
      let encoded = json.to_string(json.object(fields))
      let decoder = {
        use op <- decode.field("op", decode.string)
        use offset <- decode.field("offset", decode.int)
        use max_bytes <- decode.field("max_bytes", decode.int)
        decode.success(#(op, offset, max_bytes))
      }
      case json.parse(encoded, decoder) {
        Ok(#("media", offset, max_bytes)) ->
          actor.call(server, 5000, Ask(offset, max_bytes, _))
        _ -> Error("unexpected op in rpc_test")
      }
    }
    Ok(port.Bot(pid, call, fn() { process.kill(pid) }))
  }
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      db,
      home,
      inbox,
      fn(_, _, _) { Nil },
      fn(_) { True },
      opener,
      None,
    )
  manager.reconcile(gateway)
  let assert Ok(on_line) = process.receive(ready, 5000)
  on_line("{\"type\":\"status\",\"state\":\"online\"}")
  run(gateway, db, home, server)
  let assert Ok(mgr_pid) = manager.pid(gateway)
  process.unlink(mgr_pid)
  process.kill(mgr_pid)
  let _ = del_dir_r(home)
  Nil
}

fn emote_ref() -> String {
  let assert [emote] = media_refs.emotes("<:wave:12345678901234567>")
  emote.ref
}

/// Sizes around the page boundaries, so paging covers none, one, and several.
fn sizes() -> qcheck.Generator(Int) {
  qcheck.from_generators(qcheck.return(0), [
    qcheck.return(1),
    qcheck.return(cap - 1),
    qcheck.return(cap),
    qcheck.return(cap + 1),
    qcheck.return(2 * cap + 7),
  ])
}

fn file(size: Int) -> BitArray {
  bit_array.from_string(string.repeat("albedo", size / 6 + 1))
  |> bit_array.slice(0, size)
  |> result.unwrap(<<>>)
}

fn walk(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  ref: String,
  offset: Int,
  pages: List(BitArray),
) -> List(BitArray) {
  let assert Ok(#(page, next)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, offset)
  assert bit_array.byte_size(page) <= cap
  case next {
    Some(next) -> {
      assert next > offset
      walk(gateway, db, home, ref, next, [page, ..pages])
    }
    None -> list.reverse([page, ..pages])
  }
}

pub fn pages_from_any_offset_join_back_to_the_file_test_() -> albedo_property.Timed {
  use <- albedo_property.within(500)
  use gateway, db, home, server <- with_fixture
  let ref = emote_ref()
  use #(size, offset) <- albedo_property.run(
    20,
    qcheck.tuple2(sizes(), qcheck.bounded_int(from: 0, to: cap + 3)),
  )
  let bytes = file(size)
  actor.send(server, SetFile(bytes))
  let offset = int.min(offset, size)
  let tail =
    bit_array.slice(bytes, offset, size - offset) |> result.unwrap(<<>>)
  assert bit_array.concat(walk(gateway, db, home, ref, offset, [])) == tail
  let calls = actor.call(server, 5000, TakeCalls)
  assert list.all(calls, fn(c) { c.max_bytes == cap })
  assert rpc.media_at(gateway, db, home, session, ref) == Ok(bytes)
}

pub fn a_page_is_one_frame_and_the_last_claims_no_next_test_() -> albedo_property.Timed {
  use <- albedo_property.within(500)
  use gateway, db, home, server <- with_fixture
  let ref = emote_ref()
  use size <- albedo_property.run(20, sizes())
  let bytes = file(size)
  actor.send(server, SetFile(bytes))
  let pages = walk(gateway, db, home, ref, 0, [])
  // An empty file still answers one empty page.
  assert list.length(pages) == int.max(1, { size + cap - 1 } / cap)
  let assert Ok(#(_, next)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)
  case size <= cap {
    True -> {
      assert next == None
    }
    False -> {
      assert next == Some(cap)
    }
  }
}

pub fn invalid_offsets_and_bad_bot_chunks_are_refused_test() -> Nil {
  use gateway, db, home, server <- with_fixture
  let ref = emote_ref()
  actor.send(server, SetFile(file(9)))
  // Negative offset is refused locally before contacting the bot.
  assert rpc.media_chunk_at(gateway, db, home, session, ref, -1)
    == Error(#("invalid", "offset must be nonnegative"))
  assert actor.call(server, 5000, TakeCalls) == []
  assert rpc.media_chunk_at(gateway, db, home, session, ref, 9)
    == Ok(#(<<>>, None))
  assert rpc.media_chunk_at(gateway, db, home, session, ref, 10)
    == Error(#("discord", "offset is past the end of that discord file"))

  // A page larger than `media_page_bytes` is refused.
  let oversized = file(cap + 1)
  actor.send(server, SetHandler(fn(_, _) { Ok(media_json(oversized, None)) }))
  let assert Error(#("discord", _)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)

  // Non-progressing or misaligned `next_offset` is refused.
  actor.send(
    server,
    SetHandler(fn(_, _) { Ok(media_json(<<1, 2, 3>>, Some(0))) }),
  )
  let assert Error(#("discord", _)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)
  actor.send(
    server,
    SetHandler(fn(_, _) { Ok(media_json(<<1, 2, 3>>, Some(99))) }),
  )
  let assert Error(#("discord", _)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)

  // Total exceeding 20 MiB is refused.
  let full_page = file(cap)
  actor.send(
    server,
    SetHandler(fn(offset, _) {
      case offset < 4 * cap {
        True -> Ok(media_json(full_page, Some(offset + cap)))
        False -> Ok(media_json(<<1>>, None))
      }
    }),
  )
  assert rpc.media_at(gateway, db, home, session, ref)
    == Error(#("invalid", "that discord file is bigger than 20 MiB"))
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
