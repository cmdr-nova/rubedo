//// What the Discord bot hears reaches its session's inbox at most once, by
//// the channel's delivery mode and the DM whitelist.
////
//// Defects: a message or reaction posted twice (a catch-up replay after a
//// reconnect, a repeated reaction event), the bot's own message or
//// reaction posted, a DM from someone not whitelisted posted, a channel
//// that is off (or a thread under it) posted, a mentions-only channel
//// posting an unmentioned message or a reaction to someone else's message,
//// a `turn` channel steering the running turn, or a `tool` channel waiting
//// for the turn's end. Generated histories of messages, replays, reactions,
//// whitelist additions, and channel settings over small id pools run
//// through `ingest.ingest` and `ingest.ingest_reaction` on an in-memory
//// store and against a model that maps each letter id to its delivery.
//// These replaced the catch-up, reaction, and no-answer cases of
//// `extensions/discord/e2e/discord_test.py`; the bot process and its wire are
//// `discord_gateway_test.py`'s.

import albedo/history/conversation
import albedo/session/inbox
import albedo/storage/core_store
import albedo/support/store_fixture
import albedo/transfer/moves
import albedo/transfer/transfers
import albedo_ext_discord/ingest
import albedo_ext_discord/ledger
import albedo_model as types
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import qcheck.{type Generator}
import sqlight

const session = "discord-session"

const bot = "bot-1"

const owner = "100000000000000001"

const self = "100000000000000009"

const friend = "100000000000000002"

const stranger = "100000000000000003"

/// Channels 1 and 2; 3 is a thread under 1.
fn channel_id(n: Int) -> String {
  "20000000000000000" <> int_digit(n)
}

fn int_digit(n: Int) -> String {
  case n {
    1 -> "1"
    2 -> "2"
    _ -> "3"
  }
}

fn parent(n: Int) -> Option(String) {
  case n {
    3 -> Some(channel_id(1))
    _ -> None
  }
}

type Author {
  Owner
  Friend
  Stranger
  Itself
}

fn author_id(author: Author) -> String {
  case author {
    Owner -> owner
    Friend -> friend
    Stranger -> stranger
    Itself -> self
  }
}

type Op {
  /// A DM (`channel` 0) or a guild message in channel 1–3. A repeated id
  /// is the catch-up replay of the same message.
  Say(channel: Int, id: Int, author: Author, mentions: Bool)
  /// A reaction event `event` to message `id`, written by `on_bot` or not.
  React(channel: Int, event: Int, id: Int, author: Author, on_bot: Bool)
  Allow(Author)
  /// `delivery` is off, turn or tool; channels 1 and 2 only.
  Set(channel: Int, delivery: String, mentions_only: Bool)
}

type Model {
  Model(
    allowed: Set(String),
    channels: Dict(Int, #(String, Bool)),
    letters: Dict(String, String),
  )
}

fn ops() -> List(#(Int, Generator(Op))) {
  let channel = qcheck.bounded_int(0, 3)
  let author =
    qcheck.from_generators(qcheck.return(Owner), [
      qcheck.return(Friend),
      qcheck.return(Stranger),
      qcheck.return(Itself),
    ])
  [
    #(
      5,
      qcheck.map4(channel, qcheck.bounded_int(1, 4), author, qcheck.bool(), Say),
    ),
    #(3, {
      use #(channel, event) <- qcheck.bind(qcheck.tuple2(
        channel,
        qcheck.bounded_int(1, 3),
      ))
      use #(id, author, on_bot) <- qcheck.map(qcheck.tuple3(
        qcheck.bounded_int(1, 4),
        author,
        qcheck.bool(),
      ))
      React(channel, event, id, author, on_bot)
    }),
    #(1, qcheck.map(author, Allow)),
    #(
      3,
      qcheck.map3(
        qcheck.bounded_int(1, 2),
        qcheck.from_generators(qcheck.return("off"), [
          qcheck.return("turn"),
          qcheck.return("tool"),
        ]),
        qcheck.bool(),
        Set,
      ),
    ),
  ]
}

fn message_id(channel: Int, id: Int) -> String {
  "3000000000000000" <> int_digit(channel) <> int_digit(id)
}

fn start() -> #(store.Store, storage.Storage) {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(Nil) =
    store.writing(db, extension_sql.create_session_extensions)
  let assert Ok(_) =
    store_fixture.write(
      db,
      "INSERT INTO session_extensions(session,name,enabled) VALUES(?,'discord',1)",
      [sqlight.text(session)],
    )
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        session,
        "discord",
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
  let scope = storage.new(db, "discord", ledger.tables)
  let assert Ok(Nil) = ledger.initialise(scope, inbox.extension_inbox())
  let assert Ok(_) =
    store_fixture.write(
      db,
      "INSERT INTO discord_bots(id,session,name,token,owner_id,created_at,user_id) VALUES(?,?,'bot','token',?,0,?)",
      [
        sqlight.text(bot),
        sqlight.text(session),
        sqlight.text(owner),
        sqlight.text(self),
      ],
    )
  #(db, scope)
}

fn author(of: Author) -> ingest.Author {
  ingest.Author(author_id(of), "user", None, of == Itself)
}

/// The channel's (delivery, mentions_only), following a thread's parent.
fn config(model: Model, channel: Int) -> Option(#(String, Bool)) {
  let own = case channel {
    3 -> 1
    n -> n
  }
  dict.get(model.channels, own) |> option.from_result
}

fn steer_or_after(delivery: String) -> String {
  case delivery {
    "tool" -> "steer"
    _ -> "wait"
  }
}

fn apply(
  db: store.Store,
  scope: storage.Storage,
  model: Model,
  op: Op,
) -> Model {
  case op {
    Allow(who) -> {
      let assert Ok(_) = ledger.allow(scope, bot, author_id(who), None)
      Model(..model, allowed: set.insert(model.allowed, author_id(who)))
    }
    Set(channel, delivery, mentions_only) -> {
      let assert Ok(Nil) =
        ledger.set_channel(
          scope,
          bot,
          ledger.Channel(
            channel_id(channel),
            Some("400000000000000001"),
            Some("guild"),
            Some("chan"),
            delivery,
            mentions_only,
          ),
        )
      Model(..model, channels: case delivery {
        "off" -> dict.delete(model.channels, channel)
        _ -> dict.insert(model.channels, channel, #(delivery, mentions_only))
      })
    }
    Say(channel, id, who, mentions) -> {
      let dm = channel == 0
      let message =
        ingest.Message(
          message_id(channel, id),
          channel_id(channel),
          case dm {
            True -> None
            False -> Some("400000000000000001")
          },
          None,
          None,
          parent(channel),
          dm,
          "hello",
          None,
          author(who),
          None,
          mentions,
          None,
          [],
          [],
        )
      let assert Ok(_) =
        ingest.ingest(
          scope,
          inbox.extension_inbox(),
          bot,
          Some(self),
          message,
          1500,
        )
      let delivery = case dm, who {
        _, Itself -> None
        True, _ ->
          case who == Owner || set.contains(model.allowed, author_id(who)) {
            True -> Some("steer")
            False -> None
          }
        False, _ ->
          case config(model, channel) {
            None -> None
            Some(#(_, True)) if !mentions -> None
            Some(#(delivery, _)) -> Some(steer_or_after(delivery))
          }
      }
      post(model, ingest.letter_id(bot, message.id), delivery)
    }
    React(channel, event, id, who, on_bot) -> {
      let dm = channel == 0
      let reaction =
        ingest.Reaction(
          "50000000000000000" <> int_digit(event),
          message_id(channel, id),
          channel_id(channel),
          case dm {
            True -> None
            False -> Some("400000000000000001")
          },
          None,
          None,
          parent(channel),
          author(who),
          None,
          "👍",
          Some(case on_bot {
            True -> self
            False -> stranger
          }),
        )
      let assert Ok(_) =
        ingest.ingest_reaction(
          scope,
          inbox.extension_inbox(),
          bot,
          Some(self),
          reaction,
        )
      let delivery = case dm, who {
        _, Itself -> None
        True, _ ->
          case who == Owner || set.contains(model.allowed, author_id(who)) {
            True -> Some("steer")
            False -> None
          }
        False, _ ->
          case config(model, channel) {
            None -> None
            // No letter here is ever delivered, so mentions-only lets
            // through only reactions to the bot's own messages.
            Some(#(_, True)) if !on_bot -> None
            Some(#(delivery, _)) -> Some(steer_or_after(delivery))
          }
      }
      let _ = db
      post(model, ingest.reaction_letter_id(bot, reaction.id), delivery)
    }
  }
}

/// A letter is posted once: a later one with the same id stores nothing.
fn post(model: Model, id: String, delivery: Option(String)) -> Model {
  case delivery, dict.has_key(model.letters, id) {
    Some(delivery), False ->
      Model(..model, letters: dict.insert(model.letters, id, delivery))
    _, _ -> model
  }
}

fn letters(db: store.Store) -> Dict(String, String) {
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT id,deliver FROM mail WHERE recipient=?",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use deliver <- decode.field(1, decode.string)
        decode.success(#(id, deliver))
      },
    )
  dict.from_list(rows)
}

pub fn ingest_posts_each_letter_once_by_its_channel_rules_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use history <- albedo_property.run(
    150,
    albedo_property.sequence(ops(), 1, 30),
  )
  let #(db, scope) = start()
  list.fold(history, Model(set.new(), dict.new(), dict.new()), fn(model, op) {
    let model = apply(db, scope, model, op)
    assert letters(db) == model.letters
    model
  })
  assert store.close(db) == Ok(Nil)
}
