//// What one channel notification becomes in a session's inbox: an event
//// row in the text the wire built, held for its quiet window, and posted
//// only while the session still stands as a listener.
////
//// Defects: a row whose text, sender, or delivery is not what the poster
//// was given, a quiet window that never reaches the row or reaches another
//// pair's rows, a repeated event key posting twice, a zero window that
//// still holds, and an event posted for a session that stopped selecting
//// MCP or ended. The posting seam and the manager's reconcile are
//// `channels_manager_test`'s; this holds the daemon's own transaction.

import albedo/history/conversation
import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_ext_mcp/channels_manager
import albedo_ext_mcp/channels_wire
import albedo_model as types
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleeunit/should
import sqlight

const session = "mcp-session"

const server = "fake"

const group = "mcp-channel:fake"

fn start() -> #(store.Store, storage.Storage) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = conversation.initialise(db)
  let assert Ok(Nil) =
    conversation.create(
      db,
      session_info.Info(
        session,
        "mcp",
        "/tmp",
        "scripted",
        "m",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let scope = storage.new(db, "mcp", [])
  let assert Ok(Nil) = inbox.extension_inbox().initialise(scope)
  #(db, scope)
}

/// The row a posted event left in `mail`, in the shape the inbox keeps it.
type Row {
  Row(
    id: String,
    sender_name: String,
    kind: String,
    body: String,
    display: Option(String),
    deliver: String,
    key: Option(String),
    held_until: Option(Int),
    created_at: Int,
  )
}

fn rows(db: store.Store) -> List(Row) {
  let assert Ok(read) =
    store_fixture.read(
      db,
      "SELECT id,sender_name,kind,body,display,deliver,key,held_until,created_at FROM mail WHERE recipient=? ORDER BY created_at,id",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use sender_name <- decode.field(1, decode.string)
        use kind <- decode.field(2, decode.string)
        use body <- decode.field(3, decode.string)
        use display <- decode.field(4, decode.optional(decode.string))
        use deliver <- decode.field(5, decode.string)
        use key <- decode.field(6, decode.optional(decode.string))
        use held_until <- decode.field(7, decode.optional(decode.int))
        use created_at <- decode.field(8, decode.int)
        decode.success(Row(
          id,
          sender_name,
          kind,
          body,
          display,
          deliver,
          key,
          held_until,
          created_at,
        ))
      },
    )
  read
}

/// The event the wire built for one pushed notification, as the manager
/// hands it to the poster: distinct keys under the pair's one group.
fn event(key: String) -> channels_manager.Post {
  let body =
    channels_wire.format(server, "hello from the channel", [#("chat_id", "C1")])
  channels_manager.Post(
    session,
    group,
    input.Input(
      to: session,
      from: input.Outside("mcp"),
      kind: letter.Event,
      text: body,
      display: body,
      delivery: letter.AfterTurn,
      key: input.Filed(key, group),
    ),
    1500,
  )
}

/// Posts through the real poster, with the standing a session answers while
/// it still takes channel events.
fn post(
  scope: storage.Storage,
  event: channels_manager.Post,
  standing: channels_manager.Standing,
) -> Result(Bool, String) {
  channels_manager.poster(scope, inbox.extension_inbox(), fn(_) { standing })(
    event,
  )
}

pub fn a_posted_event_is_the_wire_text_held_for_its_window_test() -> Nil {
  let #(db, scope) = start()
  post(scope, event("mcp-channel:1"), channels_manager.Listening)
  |> should.equal(Ok(True))
  let assert [Row(..) as row] = rows(db)
  should.equal(row.id, "mcp-channel:1")
  should.equal(row.sender_name, "mcp")
  should.equal(row.kind, "event")
  should.equal(row.body, "[mcp:fake chat_id=\"C1\"]\nhello from the channel")
  // The display text equals the text, so the row keeps none of its own.
  should.equal(row.display, None)
  should.equal(row.deliver, "wait")
  should.equal(row.key, Some(group))
  let assert Some(held_until) = row.held_until
  // The quiet window the posting transaction set, and nothing longer: the
  // deadline is within the window of the row it holds.
  should.be_true(held_until > row.created_at)
  should.be_true(held_until <= row.created_at + 1500 + 10)
}

pub fn a_repeated_event_key_stores_no_second_row_test() -> Nil {
  let #(db, scope) = start()
  post(scope, event("mcp-channel:1"), channels_manager.Listening)
  |> should.equal(Ok(True))
  post(scope, event("mcp-channel:1"), channels_manager.Listening)
  |> should.equal(Ok(False))
  should.equal(list.length(rows(db)), 1)
}

pub fn one_window_holds_every_event_of_its_pair_test() -> Nil {
  let #(db, scope) = start()
  post(scope, event("mcp-channel:1"), channels_manager.Listening)
  |> should.equal(Ok(True))
  post(scope, event("mcp-channel:2"), channels_manager.Listening)
  |> should.equal(Ok(True))
  let assert [first, second] = rows(db)
  // Both events of the pair wait out the window the newer one set, and no
  // window reaches a row of another pair's group.
  should.equal(first.key, Some(group))
  should.equal(second.key, Some(group))
  case first.held_until, second.held_until {
    Some(one), Some(two) -> should.be_true(one <= two)
    _, _ -> panic as "both events are held"
  }
}

pub fn a_zero_window_posts_without_a_hold_test() -> Nil {
  let #(db, scope) = start()
  let body = channels_wire.format(server, "at once", [])
  let posted =
    channels_manager.poster(scope, inbox.extension_inbox(), fn(_) {
      channels_manager.Listening
    })(channels_manager.Post(
      session,
      group,
      input.Input(
        to: session,
        from: input.Outside("mcp"),
        kind: letter.Event,
        text: body,
        display: body,
        delivery: letter.AfterTurn,
        key: input.Filed("mcp-channel:1", group),
      ),
      0,
    ))
  should.equal(posted, Ok(True))
  let assert [row] = rows(db)
  should.equal(row.held_until, None)
}

pub fn a_session_that_stopped_taking_events_posts_nothing_test() -> Nil {
  let #(db, scope) = start()
  post(scope, event("mcp-channel:1"), channels_manager.Suspended)
  |> should.equal(Ok(False))
  post(scope, event("mcp-channel:2"), channels_manager.Ended)
  |> should.equal(Ok(False))
  should.equal(rows(db), [])
}
