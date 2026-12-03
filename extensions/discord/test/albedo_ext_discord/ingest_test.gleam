//// a sticker-only message still needs text the model can read.

import albedo_ext_discord/extension as discord_extension
import albedo_ext_discord/ingest
import albedo_ext_discord/ledger as discord_ledger
import albedo_ext_discord/media_refs
import albedo_ext_discord/memory
import albedo_sdk/capability
import albedo_sdk/core_tables
import albedo_sdk/extension
import albedo_sdk/input
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import sqlight

pub fn recall_question_strips_the_bots_own_mentions_test() -> Nil {
  let bot = Some("900000000000000001")
  assert ingest.recall_question("!recall question", bot) == Some("question")
  assert ingest.recall_question("<@900000000000000001> !recall q", bot)
    == Some("q")
  assert ingest.recall_question("<@!900000000000000001> !recall q", bot)
    == Some("q")
  assert ingest.recall_question("<@albedo-bot:900000000000000001> !recall", bot)
    == Some("")
  assert ingest.recall_question(
      "<@albedo-bot:900000000000000001> !recall named question",
      bot,
    )
    == Some("named question")
}

pub fn recall_question_ignores_other_and_bare_mentions_test() -> Nil {
  let bot = Some("900000000000000001")
  assert ingest.recall_question(
      "<@neighbor:900000000000000033> !recall foreign question",
      bot,
    )
    == None
  assert ingest.recall_question("<@&900000000000000001> !recall q", bot) == None
  assert ingest.recall_question("<@&Mod:900000000000000001> !recall q", bot)
    == None
  assert ingest.recall_question("hello !recall q", bot) == None
  assert ingest.recall_question(
      "<@albedo-bot:900000000000000001> !recall",
      None,
    )
    == None
}

pub fn sticker_items_decode_and_render_test() -> Nil {
  let payload =
    "{\"id\":\"1\",\"channel_id\":\"2\",\"content\":\"\","
    <> "\"author\":{\"id\":\"3\",\"username\":\"alice\"},"
    <> "\"sticker_items\":[{\"id\":\"900\",\"name\":\"party parrot\",\"format_type\":4}]}"
  let assert Ok(message) = json.parse(payload, ingest.decoder())
  assert message.sticker_items == [ingest.StickerItem("900", "party parrot", 4)]
  assert ingest.excerpt(message) == Some("[sticker: party parrot]")
  assert string.ends_with(
    ingest.body(message, media_refs.Location("bot", 1, 1), None),
    "sticker: party parrot",
  )
}

fn test_store() -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: fn(_, _) { Error("unused") },
        summaries: fn(_, _) { Error("unused") },
        find: fn(_, _) { Error("unused") },
        all: fn(_) { Error("unused") },
        occupied: fn(_, _) { Error("unused") },
        standing: fn(_, _) { Error("unused") },
        importing: fn(_, _) { Error("unused") },
        info: fn(_, _) { Error("unused") },
        listing: fn(_, _, _, _) { Error("unused") },
        acp_marker: fn(_, _) { Error("unused") },
        context_use: fn(_, _) { Error("unused") },
        prompts_metadata: fn(_, _) { Error("unused") },
        prompt_snapshot: fn(_, _) { Error("unused") },
        assistant_name: fn(_, _) { Error("unused") },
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
      ),
      images: core_tables.Images(
        payload: fn(_, _) { Error("unused") },
        insert: fn(_, _) { Error("unused") },
      ),
      requests: core_tables.Requests(
        last_turn: fn(_, _) { Error("unused") },
        outputs: fn(_, _, _) { Error("unused") },
      ),
      transfers: core_tables.Transfers(occurrence: fn(_, _, _, _) {
        Error("unused")
      }),
    )
  let assert Ok(db) = store.start(":memory:", fn(_) { Ok(Nil) }, tables)
  db
}

fn dummy_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(False) },
    post_in: fn(_, _) { Ok(False) },
    post_image_event_in: fn(_, _) { Ok(False) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

pub fn memory_hooks_capture_distinguishes_peer_states_test() -> Nil {
  let db = test_store()
  let host_handle = storage.host(db)
  let discord_selection =
    selection.Selection(
      enabled_by_default: fn(name) { name == "discord" },
      session_allows: fn(_, _, name) { name == "discord" },
      raised_caps: fn() { [] },
      raise_cap: fn(_, _) { Ok(Nil) },
    )
  let assert Ok(#([], [])) =
    extension.install(
      [],
      [],
      [],
      extension.Startup(
        dummy_inbox(),
        fn(_, _, _) { Nil },
        discord_selection,
        peers.empty(),
        host_handle,
      ),
    )
  let scoped_storage =
    storage.declare(storage.new(db, "discord", []), [
      capability.Selection,
      capability.Providers,
      capability.Sessions,
    ])
  let event =
    memory.Event("s", "bot", "author", "chan", "msg", "hello", None, None)

  // Starting: Honcho is installed but has not registered yet -> fail with Error.
  let assert Ok(#(reg_starting, stop_starting)) =
    peers.start(["discord", "honcho"])
  let startup_starting =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      discord_selection,
      peers.scope(reg_starting, "discord"),
      scoped_storage,
    )
  let hooks_starting = discord_extension.memory_hooks(startup_starting)
  let assert Error("Honcho memory peer is still starting") =
    storage.writing(scoped_storage, fn(conn) {
      hooks_starting.capture(conn, event)
    })

  // Unavailable: Honcho quarantined via retain -> Ok(False).
  peers.retain(reg_starting, ["discord"])
  let assert Ok(False) =
    storage.writing(scoped_storage, fn(conn) {
      hooks_starting.capture(conn, event)
    })
  stop_starting()

  // Present: Honcho registers -> capture forwards to peer.
  let assert Ok(#(reg_present, stop_present)) =
    peers.start(["discord", "honcho"])
  let assert Ok(Nil) =
    peers.register(
      peers.scope(reg_present, "honcho"),
      peers.discord_memory(),
      peers.DiscordMemory(capture: fn(_) { Ok(True) }, wake: fn(_) { Nil }),
    )
  peers.retain(reg_present, ["discord", "honcho"])
  let hooks_present =
    discord_extension.memory_hooks(
      extension.Startup(
        ..startup_starting,
        peers: peers.scope(reg_present, "discord"),
      ),
    )
  let assert Ok(True) =
    storage.writing(scoped_storage, fn(conn) {
      hooks_present.capture(conn, event)
    })
  stop_present()

  // NotInstalled: Honcho is absent -> Ok(False).
  let assert Ok(#(reg_missing, stop_missing)) = peers.start(["discord"])
  let hooks_missing =
    discord_extension.memory_hooks(
      extension.Startup(
        ..startup_starting,
        peers: peers.scope(reg_missing, "discord"),
      ),
    )
  let assert Ok(False) =
    storage.writing(scoped_storage, fn(conn) {
      hooks_missing.capture(conn, event)
    })
  stop_missing()
  store.close(db)
}

pub fn ingest_holds_cursor_and_recall_while_honcho_is_starting_test() -> Nil {
  let db = test_store()
  let host_handle = storage.host(db)
  let discord_selection =
    selection.Selection(
      enabled_by_default: fn(name) { name == "discord" },
      session_allows: fn(_, _, name) { name == "discord" },
      raised_caps: fn() { [] },
      raise_cap: fn(_, _) { Ok(Nil) },
    )
  let assert Ok(#([], [])) =
    extension.install(
      [],
      [],
      [],
      extension.Startup(
        dummy_inbox(),
        fn(_, _, _) { Nil },
        discord_selection,
        peers.empty(),
        host_handle,
      ),
    )
  let scoped_storage =
    storage.declare(storage.new(db, "discord", discord_ledger.tables), [
      capability.Selection,
      capability.Providers,
      capability.Sessions,
      capability.Inbox,
    ])
  let assert Ok(Nil) =
    storage.query(host_handle, fn(conn) {
      let assert Ok(Nil) =
        albedo_sqlite.exec(
          "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY)",
          conn,
        )
      albedo_sqlite.exec("INSERT INTO sessions(id) VALUES ('s1')", conn)
    })
  let assert Ok(Nil) = discord_ledger.initialise(scoped_storage, dummy_inbox())
  let assert Ok(Nil) =
    storage.query(host_handle, fn(conn) {
      let assert Ok(Nil) =
        albedo_sqlite.exec(
          "INSERT INTO discord_bots(id, session, name, token, owner_id, enabled, user_id) VALUES ('bot-1', 's1', 'bot', 'tok', '900000000000000002', 1, '900000000000000001')",
          conn,
        )
      albedo_sqlite.exec(
        "INSERT INTO discord_bots(id, session, name, token, owner_id, enabled) VALUES ('unused', 's1', 'u', 't', 'o', 0)",
        conn,
      )
      |> fn(_) { Ok(Nil) }
    })

  let message =
    ingest.Message(
      id: "900000000000000100",
      channel_id: "900000000000000010",
      guild_id: None,
      guild_name: None,
      channel_name: None,
      parent_id: None,
      is_dm: True,
      content: "!recall earlier promise",
      timestamp: None,
      author: ingest.Author("900000000000000002", "owner", None, False),
      nick: None,
      mentions_me: False,
      reply_to: None,
      attachments: [],
      sticker_items: [],
    )

  let assert Ok(#(registry, stop_registry)) = peers.start(["discord", "honcho"])
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      discord_selection,
      peers.scope(registry, "discord"),
      scoped_storage,
    )
  let hooks = discord_extension.memory_hooks(startup)

  // Before Honcho registers its memory peer, Starting rolls back cursor + recall route.
  let assert Error("Honcho memory peer is still starting") =
    ingest.with_memory(
      scoped_storage,
      dummy_inbox(),
      "bot-1",
      None,
      message,
      0,
      Some(hooks),
      None,
    )
  let assert Ok([]) =
    storage.reading(host_handle, fn(conn) {
      sqlight.query(
        "SELECT last_seen FROM discord_cursors WHERE bot='bot-1'",
        conn,
        [],
        decode.at([0], decode.string),
      )
      |> fn(r) {
        case r {
          Ok(rows) -> Ok(rows)
          Error(_) -> Error("cursor read failed")
        }
      }
    })
  let assert Ok([]) =
    storage.reading(host_handle, fn(conn) {
      sqlight.query(
        "SELECT message FROM discord_memory_routes WHERE bot='bot-1'",
        conn,
        [],
        decode.at([0], decode.string),
      )
      |> fn(r) {
        case r {
          Ok(rows) -> Ok(rows)
          Error(_) -> Error("route read failed")
        }
      }
    })

  // Once Honcho registers and startup settles, replaying the message captures and commits.
  let captured = process.new_subject()
  let assert Ok(Nil) =
    peers.register(
      peers.scope(registry, "honcho"),
      peers.discord_memory(),
      peers.DiscordMemory(
        capture: fn(event) {
          process.send(captured, event)
          Ok(True)
        },
        wake: fn(_) { Nil },
      ),
    )
  peers.retain(registry, ["discord", "honcho"])
  let assert Ok(False) =
    ingest.with_memory(
      scoped_storage,
      dummy_inbox(),
      "bot-1",
      None,
      message,
      0,
      Some(hooks),
      None,
    )
  let assert Ok(event) = process.receive(captured, 1000)
  assert event.message == "900000000000000100"
  assert event.question == Some("earlier promise")
  let assert Ok(["900000000000000100"]) =
    storage.reading(host_handle, fn(conn) {
      sqlight.query(
        "SELECT last_seen FROM discord_cursors WHERE bot='bot-1'",
        conn,
        [],
        decode.at([0], decode.string),
      )
      |> fn(r) {
        case r {
          Ok(rows) -> Ok(rows)
          Error(_) -> Error("cursor read failed")
        }
      }
    })
  let assert Ok(["900000000000000100"]) =
    storage.reading(host_handle, fn(conn) {
      sqlight.query(
        "SELECT message FROM discord_memory_routes WHERE bot='bot-1' AND recall=1",
        conn,
        [],
        decode.at([0], decode.string),
      )
      |> fn(r) {
        case r {
          Ok(rows) -> Ok(rows)
          Error(_) -> Error("route read failed")
        }
      }
    })
  stop_registry()
  store.close(db)
}
