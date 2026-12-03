//// Discord HTTP service routes: method/path dispatch, list and detail ETag
//// parity, and If-Match enforcement across create, list, patch, and delete.

import albedo_ext_discord/extension
import albedo_ext_discord/generated/sql/ledger_sql
import albedo_ext_discord/generated/sql/memory_sql
import albedo_ext_discord/generated/sql/refs_sql
import albedo_ext_discord/ledger
import albedo_ext_discord/manager
import albedo_ext_discord/service
import albedo_sdk/command
import albedo_sdk/core_tables
import albedo_sdk/extension as sdk_extension
import albedo_sdk/hosts
import albedo_sdk/http_api
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/location
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree
import albedo_sqlite
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import mist
import sqlight

fn dummy_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: fn(_, _) { Error("unused") },
      summaries: fn(_, _) { Error("unused") },
      find: fn(_, _) { Error("unused") },
      all: fn(_) { Error("unused") },
      occupied: fn(_, _) { Error("unused") },
      standing: fn(_, session) {
        case session == "sess-1" {
          True -> Ok(Some(session_info.Standing(False, False)))
          False -> Ok(None)
        }
      },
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
}

fn test_daemon(ledger_store: store.Store) -> sdk_extension.Daemon {
  let scoped =
    storage.new(ledger_store, "discord", ledger.tables)
    |> storage.declare(extension.uses)
  let home =
    "/tmp/albedo-discord-service-" <> int.to_string(int.random(1_000_000_000))
  assert worktree.ensure_dir(home) == Ok(Nil)
  sdk_extension.Daemon(
    home,
    input.Inbox(
      initialise: fn(_) { Ok(Nil) },
      post: fn(_, _) { Ok(False) },
      post_in: fn(_, _) { Ok(False) },
      post_image_event_in: fn(_, _) { Ok(False) },
      defer_events_in: fn(_, _, _, _) { Ok(Nil) },
      withdraw: fn(_, _, _) { Ok(False) },
      waiting: fn(_, _, _) { Ok([]) },
    ),
    fn(_, _, _) { Error("unused") },
    fn(_, _) { [] },
    fn(_) { fn(_, _) { [] } },
    fn() { [] },
    fn() { Ok([]) },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_, _) { "" },
    fn(s) {
      command.Context(fn(_) { Ok(command.JsonState(json.null())) }, s, fn() {
        Error(Nil)
      })
    },
    fn(_) { Error("unused") },
    fn() { Error(Nil) },
    kernel.Jobs(list: fn(_, _) { Ok([]) }, read: fn(_, _, _, _, _) {
      Error(kernel.Unavailable("unused"))
    }),
    hosts.Hosts(
      observe: fn(t, _) {
        hosts.Observation(t, "unknown", None, None, None, None)
      },
      exists: fn(_, _) { Error(hosts.Warming) },
      workspace: fn(_) { Error(location.Invalid("/missing")) },
    ),
    worktree.no_origins(),
    fn(_) { dict.new() },
    scoped,
  )
}

fn initialise_db(conn: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(albedo_sqlite.exec(
    "CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY);
     INSERT OR IGNORE INTO sessions(id) VALUES ('sess-1');",
    on: conn,
  ))
  use _ <- result.try(ledger_sql.initialise_schema(db: conn))
  use _ <- result.try(ledger_sql.add_token_ref(db: conn))
  use _ <- result.try(refs_sql.initialise_schema(db: conn))
  memory_sql.initialise(conn)
}

fn body_text(resp: response.Response(mist.ResponseData)) -> String {
  let assert mist.Bytes(bytes) = resp.body
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(bytes))
  text
}

fn json_request(
  method: http.Method,
  content_type: String,
  payload: String,
) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(method)
  |> request.set_header("accept", "application/json")
  |> request.set_header("content-type", content_type)
  |> request.set_body(bit_array.from_string(payload))
}

fn empty_request(method: http.Method) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(method)
  |> request.set_header("accept", "application/json")
  |> request.set_body(<<>>)
}

pub fn routes_dispatch_404_and_405_before_body_test() -> Nil {
  let assert Ok(ledger_store) =
    store.start(":memory:", initialise_db, dummy_tables())
  let daemon = test_daemon(ledger_store)
  let routes = service.routes(manager.new(), daemon)

  let not_found =
    http_api.dispatch(routes, daemon, ["unknown"], empty_request(http.Get))
  assert not_found.status == 404

  let method_not_allowed =
    http_api.dispatch(
      routes,
      daemon,
      ["bots"],
      json_request(http.Put, "text/plain", "{bad"),
    )
  assert method_not_allowed.status == 405
  assert response.get_header(method_not_allowed, "allow") == Ok("GET, POST")

  assert store.close(ledger_store) == Ok(Nil)
  assert worktree.delete_tree(daemon.home) == Ok(Nil)
}

pub fn bot_lifecycle_uses_etag_and_if_match_test() -> Nil {
  let assert Ok(ledger_store) =
    store.start(":memory:", initialise_db, dummy_tables())
  let daemon = test_daemon(ledger_store)
  let routes = service.routes(manager.new(), daemon)

  let created =
    http_api.dispatch(
      routes,
      daemon,
      ["bots"],
      json_request(
        http.Post,
        "application/json",
        json.object([
          #("session_id", json.string("sess-1")),
          #("name", json.string("albedo")),
          #("token", json.string("MTIzNDU2Nzg5MDEyMzQ1Njc4.abc.xyz")),
          #("owner_id", json.string("80351110224678912")),
        ])
          |> json.to_string,
      ),
    )
  assert created.status == 201
  let created_text = body_text(created)
  let assert Ok(id) = json.parse(created_text, decode.at(["id"], decode.string))
  let assert Ok(etag1) =
    json.parse(created_text, decode.at(["etag"], decode.string))
  assert !string.contains(created_text, "\"revision\"")
  assert response.get_header(created, "location")
    == Ok("/extensions/discord/bots/" <> id)
  assert response.get_header(created, "etag") == Ok(etag1)

  let listed =
    http_api.dispatch(routes, daemon, ["bots"], empty_request(http.Get))
  assert listed.status == 200
  let listed_text = body_text(listed)
  assert !string.contains(listed_text, "\"revision\"")
  let assert Ok(list_etags) =
    json.parse(
      listed_text,
      decode.at(["items"], decode.list(decode.at(["etag"], decode.string))),
    )
  assert list_etags == [etag1]

  let fetched =
    http_api.dispatch(routes, daemon, ["bots", id], empty_request(http.Get))
  assert fetched.status == 200
  assert response.get_header(fetched, "etag") == Ok(etag1)

  let missing_if_match =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      json_request(
        http.Patch,
        "application/merge-patch+json",
        "{\"enabled\":false}",
      ),
    )
  assert missing_if_match.status == 428
  assert string.contains(body_text(missing_if_match), "precondition_required")

  let stale_patch =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      json_request(
        http.Patch,
        "application/merge-patch+json",
        "{\"enabled\":false}",
      )
        |> request.set_header(
          "if-match",
          http_api.revision_etag_key("discord_bot", id, 99),
        ),
    )
  assert stale_patch.status == 412
  assert string.contains(body_text(stale_patch), "precondition_failed")

  let legacy_revision_field =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      json_request(
        http.Patch,
        "application/merge-patch+json",
        "{\"revision\":1,\"enabled\":false}",
      )
        |> request.set_header("if-match", etag1),
    )
  assert legacy_revision_field.status == 400

  let patched =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      json_request(
        http.Patch,
        "application/merge-patch+json",
        "{\"enabled\":false}",
      )
        |> request.set_header("if-match", etag1),
    )
  assert patched.status == 200
  let patched_text = body_text(patched)
  let assert Ok(etag2) =
    json.parse(patched_text, decode.at(["etag"], decode.string))
  assert etag2 != etag1
  assert response.get_header(patched, "etag") == Ok(etag2)

  // Regression: a channel or a DM allow-list entry is configuration, so it
  // advances the revision and an If-Match taken before no longer deletes the
  // bot. A pending DM request and its dismissal are not configuration and
  // leave the ETag as it was.
  let current = fn() {
    let fetched =
      http_api.dispatch(routes, daemon, ["bots", id], empty_request(http.Get))
    let assert Ok(etag) = response.get_header(fetched, "etag")
    let assert Ok(#(channels, requests)) =
      json.parse(body_text(fetched), {
        use channels <- decode.field("channels", decode.int)
        use requests <- decode.field("requests", decode.int)
        decode.success(#(channels, requests))
      })
    assert json.parse(body_text(fetched), decode.at(["etag"], decode.string))
      == Ok(etag)
    #(etag, #(channels, requests))
  }
  let channel =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id, "channels", "80351110224678913"],
      json_request(http.Put, "application/json", "{\"delivery\":\"turn\"}"),
    )
  assert channel.status == 200
  let #(etag3, #(channels, _)) = current()
  assert channels == 1
  assert etag3 != etag2
  let stale_after_channel =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      empty_request(http.Delete) |> request.set_header("if-match", etag2),
    )
  assert stale_after_channel.status == 412
  let allowed =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id, "dms", "80351110224678914"],
      json_request(http.Put, "application/json", "{\"name\":\"friend\"}"),
    )
  assert allowed.status == 200
  let #(etag4, _) = current()
  assert etag4 != etag3
  let disallowed =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id, "dms", "80351110224678914"],
      empty_request(http.Delete),
    )
  assert disallowed.status == 200
  let #(etag5, _) = current()
  assert etag5 != etag4
  let assert Ok(Nil) =
    storage.query(daemon.storage, fn(connection) {
      ledger.refuse(connection, id, "80351110224678915", "stranger", "hi")
    })
  let #(etag6, #(_, requests)) = current()
  assert requests == 1
  assert etag6 == etag5
  let dismissed =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id, "requests", "80351110224678915"],
      empty_request(http.Delete),
    )
  assert dismissed.status == 200
  let #(etag7, #(_, requests)) = current()
  assert requests == 0
  assert etag7 == etag6
  let etag2 = etag7

  let missing_delete =
    http_api.dispatch(routes, daemon, ["bots", id], empty_request(http.Delete))
  assert missing_delete.status == 428

  let stale_delete =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      empty_request(http.Delete) |> request.set_header("if-match", etag1),
    )
  assert stale_delete.status == 412

  let deleted =
    http_api.dispatch(
      routes,
      daemon,
      ["bots", id],
      empty_request(http.Delete) |> request.set_header("if-match", etag2),
    )
  assert deleted.status == 200
  assert json.parse(body_text(deleted), decode.at(["deleted"], decode.string))
    == Ok(id)

  let after_delete =
    http_api.dispatch(routes, daemon, ["bots", id], empty_request(http.Get))
  assert after_delete.status == 404

  assert store.close(ledger_store) == Ok(Nil)
  assert worktree.delete_tree(daemon.home) == Ok(Nil)
}

/// A bot made through the routes: its ID and first ETag.
fn created_bot(
  routes: List(http_api.Route(sdk_extension.Daemon)),
  daemon: sdk_extension.Daemon,
) -> #(String, String) {
  let created =
    http_api.dispatch(
      routes,
      daemon,
      ["bots"],
      json_request(
        http.Post,
        "application/json",
        json.object([
          #("session_id", json.string("sess-1")),
          #("name", json.string("albedo")),
          #("token", json.string("MTIzNDU2Nzg5MDEyMzQ1Njc4.abc.xyz")),
          #("owner_id", json.string("80351110224678912")),
        ])
          |> json.to_string,
      ),
    )
  assert created.status == 201
  let assert Ok(id) =
    json.parse(body_text(created), decode.at(["id"], decode.string))
  let assert Ok(etag) = response.get_header(created, "etag")
  #(id, etag)
}

fn patch_bot(
  routes: List(http_api.Route(sdk_extension.Daemon)),
  daemon: sdk_extension.Daemon,
  id: String,
  etag: String,
  body: String,
) -> response.Response(mist.ResponseData) {
  http_api.dispatch(
    routes,
    daemon,
    ["bots", id],
    json_request(http.Patch, "application/merge-patch+json", body)
      |> request.set_header("if-match", etag),
  )
}

/// Regression: the token is never shown, so an ETag that hashed only what
/// the bot shows let a second client replace a token the first had just
/// replaced.
pub fn a_token_change_is_a_new_revision_test() -> Nil {
  let assert Ok(ledger_store) =
    store.start(":memory:", initialise_db, dummy_tables())
  let daemon = test_daemon(ledger_store)
  let routes = service.routes(manager.new(), daemon)
  let #(id, etag) = created_bot(routes, daemon)
  let token = fn(token) { "{\"token\":\"" <> token <> "\"}" }

  let first =
    patch_bot(
      routes,
      daemon,
      id,
      etag,
      token("MTIzNDU2Nzg5MDEyMzQ1Njc4.def.uvw"),
    )
  assert first.status == 200
  assert !string.contains(body_text(first), "MTIzNDU2")
  assert response.get_header(first, "etag") != Ok(etag)
  let second =
    patch_bot(
      routes,
      daemon,
      id,
      etag,
      token("MTIzNDU2Nzg5MDEyMzQ1Njc4.ghi.rst"),
    )
  assert second.status == 412

  assert store.close(ledger_store) == Ok(Nil)
  assert worktree.delete_tree(daemon.home) == Ok(Nil)
}

/// Writers that observed the same ETag race on the store's writer: exactly
/// one replaces the bot, and every other one is refused.
pub fn competing_writers_land_once_test() -> Nil {
  let assert Ok(ledger_store) =
    store.start(":memory:", initialise_db, dummy_tables())
  let daemon = test_daemon(ledger_store)
  let routes = service.routes(manager.new(), daemon)
  let #(id, etag) = created_bot(routes, daemon)

  let replies = process.new_subject()
  let writers = [1, 2, 3, 4, 5, 6, 7, 8]
  list.each(writers, fn(writer) {
    process.spawn(fn() {
      let reply =
        patch_bot(
          routes,
          daemon,
          id,
          etag,
          "{\"name\":\"writer" <> int_text(writer) <> "\"}",
        )
      process.send(replies, reply.status)
    })
  })
  let statuses =
    list.map(writers, fn(_) {
      let assert Ok(status) = process.receive(replies, 10_000)
      status
    })
  assert list.count(statuses, fn(status) { status == 200 }) == 1
  assert list.count(statuses, fn(status) { status == 412 }) == 7

  assert store.close(ledger_store) == Ok(Nil)
  assert worktree.delete_tree(daemon.home) == Ok(Nil)
}

fn int_text(value: Int) -> String {
  int.to_string(value)
}

/// Regression: an ETag that hashed the gateway's state refused an edit
/// whenever the bot reconnected between the client's read and its write.
pub fn a_gateway_transition_keeps_the_etag_test() -> Nil {
  let assert Ok(ledger_store) =
    store.start(":memory:", initialise_db, dummy_tables())
  let daemon = test_daemon(ledger_store)
  let gateway = manager.new()
  let routes = service.routes(gateway, daemon)
  let #(id, etag) = created_bot(routes, daemon)
  let state = fn() {
    let fetched =
      http_api.dispatch(routes, daemon, ["bots", id], empty_request(http.Get))
    let assert Ok(state) =
      json.parse(body_text(fetched), decode.at(["state"], decode.string))
    #(state, response.get_header(fetched, "etag"))
  }
  let #(before, read) = state()
  assert read == Ok(etag)

  let assert Ok(_) =
    manager.start_with(
      gateway,
      daemon.storage,
      daemon.home,
      daemon.inbox,
      fn(_, _, _) { Nil },
      fn(_) { True },
      fn(_, _) { Error("no gateway in tests") },
      None,
    )
  manager.reconcile(gateway)
  let #(after, read) = state()
  assert after != before
  assert read == Ok(etag)
  assert patch_bot(routes, daemon, id, etag, "{\"enabled\":false}").status
    == 200

  let assert Ok(pid) = manager.pid(gateway)
  process.unlink(pid)
  process.kill(pid)
  assert store.close(ledger_store) == Ok(Nil)
  assert worktree.delete_tree(daemon.home) == Ok(Nil)
}
