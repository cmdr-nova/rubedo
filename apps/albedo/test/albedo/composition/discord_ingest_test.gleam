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
import albedo_clock
import albedo_ext_discord/ingest
import albedo_ext_discord/ledger
import albedo_model as types
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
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
      let delivery = expected_delivery(model, channel, who, mentions)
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
      let delivery = expected_delivery(model, channel, who, on_bot)
      let _ = db
      post(model, ingest.reaction_letter_id(bot, reaction.id), delivery)
    }
  }
}

fn expected_delivery(
  model: Model,
  channel: Int,
  who: Author,
  directed_at_bot: Bool,
) -> Option(String) {
  case channel == 0, who {
    _, Itself -> None
    True, _ ->
      case who == Owner || set.contains(model.allowed, author_id(who)) {
        True -> Some("steer")
        False -> None
      }
    False, _ ->
      case config(model, channel) {
        None -> None
        Some(#(_, True)) if !directed_at_bot -> None
        Some(#(delivery, _)) -> Some(steer_or_after(delivery))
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

const dm_channel = "200000000000000009"

/// A message (a DM in channel 0, from the owner) or someone typing, in the DM
/// or guild channel 1 or 2; or a channel's holds running out.
type Burst {
  Speak(channel: Int, who: Author)
  Type(channel: Int, who: Author)
  Lapse(channel: Int)
}

fn burst_channel(n: Int) -> String {
  case n {
    0 -> dm_channel
    n -> channel_id(n)
  }
}

fn bursts() -> List(#(Int, Generator(Burst))) {
  let channel = qcheck.bounded_int(0, 2)
  let author =
    qcheck.from_generators(qcheck.return(Owner), [
      qcheck.return(Friend),
      qcheck.return(Itself),
    ])
  [
    #(4, qcheck.map2(channel, author, Speak)),
    #(4, qcheck.map2(channel, author, Type)),
    #(1, qcheck.map(channel, Lapse)),
  ]
}

type Hold {
  Hold(channel: Int, created: Int, held: Int)
}

fn holds(db: store.Store, channels: Dict(String, Int)) -> Dict(String, Hold) {
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT id,created_at,held_until FROM mail WHERE recipient=? AND held_until IS NOT NULL",
      [sqlight.text(session)],
      {
        use id <- decode.field(0, decode.string)
        use created <- decode.field(1, decode.int)
        use held <- decode.field(2, decode.int)
        decode.success(#(id, created, held))
      },
    )
  list.filter_map(rows, fn(row) {
    case dict.get(channels, row.0) {
      Ok(channel) -> Ok(#(row.0, Hold(channel, row.1, row.2)))
      Error(Nil) -> Error(Nil)
    }
  })
  |> dict.from_list
}

const cap = 7000

const debounce = 1500

/// Defects: a guild message starting its turn without the 0.5–2.5 s jitter
/// (bots woken by one message collide), a DM delayed by it, typing by
/// someone else in a guild channel not holding every message waiting there
/// (only its own author's), the bot's own typing holding its messages,
/// typing in one channel holding another's, typing reopening a hold that ran
/// out, or any hold passing 7 s after its message (a peer typing forever
/// deadlocks the bot).
pub fn typing_holds_a_channels_burst_up_to_its_cap_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use history <- albedo_property.run(
    100,
    albedo_property.sequence(bursts(), 1, 30),
  )
  let #(db, scope) = start()
  list.each([1, 2], fn(n) {
    let assert Ok(Nil) =
      ledger.set_channel(
        scope,
        bot,
        ledger.Channel(
          channel_id(n),
          Some("400000000000000001"),
          Some("guild"),
          Some("chan"),
          "tool",
          False,
        ),
      )
  })
  list.index_fold(history, dict.new(), fn(channels, op, index) {
    let before = holds(db, channels)
    let now = albedo_clock.system_ms()
    let channels = burst(db, scope, channels, before, op, index, now)
    let after = holds(db, channels)
    dict.each(after, fn(id, hold) {
      assert hold.held <= hold.created + cap
      check_hold(op, dict.get(before, id), hold, new_holds(before, after), now)
    })
    channels
  })
  assert store.close(db) == Ok(Nil)
}

fn burst(
  db: store.Store,
  scope: storage.Storage,
  channels: Dict(String, Int),
  before: Dict(String, Hold),
  op: Burst,
  index: Int,
  now: Int,
) -> Dict(String, Int) {
  case op {
    Speak(channel, who) -> speak(scope, channels, channel, who, index)
    Type(channel, who) -> {
      let assert Ok(Nil) =
        ingest.typing(
          scope,
          inbox.extension_inbox(),
          bot,
          Some(self),
          burst_channel(channel),
          author_id(who),
        )
      channels
    }
    Lapse(channel) -> {
      dict.each(before, fn(id, hold) { lapse(db, id, hold, channel, now) })
      channels
    }
  }
}

fn speak(
  scope: storage.Storage,
  channels: Dict(String, Int),
  channel: Int,
  who: Author,
  index: Int,
) -> Dict(String, Int) {
  let dm = channel == 0
  let guild = case dm {
    True -> None
    False -> Some("400000000000000001")
  }
  let message =
    ingest.Message(
      "31000000000000" <> int.to_string(1000 + index),
      burst_channel(channel),
      guild,
      None,
      None,
      None,
      dm,
      "hello",
      None,
      author(who),
      None,
      False,
      None,
      [],
      [],
    )
  let assert Ok(posted) =
    ingest.ingest(
      scope,
      inbox.extension_inbox(),
      bot,
      Some(self),
      message,
      debounce,
    )
  case posted {
    True -> dict.insert(channels, ingest.letter_id(bot, message.id), channel)
    False -> channels
  }
}

fn lapse(
  db: store.Store,
  id: String,
  hold: Hold,
  channel: Int,
  now: Int,
) -> Nil {
  use <- bool.guard(when: hold.channel != channel, return: Nil)
  let assert Ok(Nil) =
    store_fixture.write(db, "UPDATE mail SET held_until=? WHERE id=?", [
      sqlight.int(now - 1),
      sqlight.text(id),
    ])
  Nil
}

fn new_holds(
  before: Dict(String, Hold),
  after: Dict(String, Hold),
) -> List(Hold) {
  dict.filter(after, fn(id, _) { !dict.has_key(before, id) })
  |> dict.values
}

fn check_hold(
  op: Burst,
  previous: Result(Hold, Nil),
  hold: Hold,
  fresh: List(Hold),
  now: Int,
) -> Nil {
  case op, previous {
    Speak(channel, _), Error(Nil) -> check_quiet(channel, hold)
    Speak(channel, _), Ok(old) if old.channel == channel ->
      check_reset(old, hold, fresh)
    Type(channel, who), Ok(old) if old.channel == channel && who != Itself ->
      check_typed(old, hold, now)
    Lapse(channel), Ok(old) if old.channel == channel -> Nil
    _, Ok(old) -> {
      assert hold == old
    }
    _, Error(Nil) -> panic as "a hold appeared without a message"
  }
}

/// A new message waits the debounce, and a guild one 0.5–2.5 s more.
fn check_quiet(channel: Int, hold: Hold) -> Nil {
  let quiet = hold.held - hold.created
  let #(least, most) = case channel {
    0 -> #(debounce, debounce + 50)
    _ -> #(debounce + 500, debounce + 2550)
  }
  assert quiet >= least && quiet <= most
}

/// A new message in the channel moves every waiting one to its window,
/// never past their own cap.
fn check_reset(old: Hold, hold: Hold, fresh: List(Hold)) -> Nil {
  case fresh {
    [newest] -> {
      assert hold.held == int.min(newest.held, hold.created + cap)
    }
    _ -> {
      assert hold == old
    }
  }
}

/// Someone else typing extends a running hold to its cap and leaves one that
/// ran out alone.
fn check_typed(old: Hold, hold: Hold, now: Int) -> Nil {
  case old.held > now + 50, old.held <= now {
    True, _ -> {
      assert hold.held == hold.created + cap
    }
    _, True -> {
      assert hold == old
    }
    False, False -> Nil
  }
}
