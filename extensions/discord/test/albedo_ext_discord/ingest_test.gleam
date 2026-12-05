//// a sticker-only message still needs text the model can read.

import albedo_ext_discord/extension as discord_extension
import albedo_ext_discord/ingest
import albedo_ext_discord/media_refs
import albedo_ext_discord/memory
import albedo_sdk/capability
import albedo_sdk/core_tables
import albedo_sdk/extension
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string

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

/// A store where every session stands active and `discord` is enabled by
/// default, so selection lets each capture through.
fn test_store() -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: fn(_, _) { Error("unused") },
        summaries: fn(_, _) { Error("unused") },
        find: fn(_, _) { Error("unused") },
        all: fn(_) { Error("unused") },
        occupied: fn(_, _) { Error("unused") },
        standing: fn(_, _) {
          Ok(Some(session_info.Standing(importing: False, moved: False)))
        },
        importing: fn(_, _) { Error("unused") },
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
        open_counts: fn(_, _) { Ok([]) },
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
  let assert Ok(db) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(extension_sql.create_session_extensions(conn))
        grants.publish_in(conn, ["discord"])
      },
      tables,
    )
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
        sdk_kernel.no_events(),
      ),
    )
  // Installing no extensions published an empty default set; Discord is on.
  let assert Ok(_) = store.writing(db, grants.publish_in(_, ["discord"]))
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
      sdk_kernel.no_events(),
    )
  let hooks_starting = discord_extension.memory_hooks(startup_starting)
  let assert Error("Honcho memory peer is still starting") =
    storage.writing(scoped_storage, fn(conn) {
      hooks_starting.prepare()(conn, event)
    })

  // Unavailable: Honcho quarantined via retain -> Ok(False).
  peers.retain(reg_starting, ["discord"])
  let assert Ok(False) =
    storage.writing(scoped_storage, fn(conn) {
      hooks_starting.prepare()(conn, event)
    })
  stop_starting()

  // Present: Honcho registers -> capture forwards to peer.
  let assert Ok(#(reg_present, stop_present)) =
    peers.start(["discord", "honcho"])
  let assert Ok(Nil) =
    peers.register(
      peers.scope(reg_present, "honcho"),
      peers.discord_memory(),
      peers.DiscordMemory(prepare: fn() { fn(_) { Ok(True) } }, wake: fn(_) {
        Nil
      }),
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
      hooks_present.prepare()(conn, event)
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
      hooks_missing.prepare()(conn, event)
    })
  stop_missing()
  assert store.close(db) == Ok(Nil)
}
