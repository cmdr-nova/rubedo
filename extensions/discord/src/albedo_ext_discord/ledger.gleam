//// Durable Discord bots: one per session, the channels each one sees, the
//// people allowed to DM it, refused DMs, and the newest message seen in each
//// channel. Tokens leave this module only through `runnable`, for the bot
//// process environment. The handles and message numbers the session uses
//// are in `refs`.

import albedo_clock
import albedo_ext_discord/generated/sql/bots_sql
import albedo_ext_discord/generated/sql/channels_sql
import albedo_ext_discord/generated/sql/ledger_sql
import albedo_ext_discord/generated/sql/memory_sql
import albedo_sqlite

import albedo_bytes/scalars
import albedo_ext_discord/generated/sql/refs_sql
import albedo_sdk/input
import albedo_sdk/mail
import albedo_sdk/sessions
import albedo_sdk/storage
import gleam/bit_array
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

/// The tables this extension keeps its bots, channels, people, requests,
/// cursors, and refs in.
pub const tables = [
  "discord_bots", "discord_channels", "discord_allowed", "discord_requests",
  "discord_cursors", "discord_channel_refs", "discord_message_refs",
  "discord_memory_epochs", "discord_memory_routes",
]

pub type Bot {
  Bot(
    id: String,
    session: String,
    name: String,
    owner_id: String,
    enabled: Bool,
    /// From READY, or before that the bot user id the token carries.
    application_id: Option(String),
    user_id: Option(String),
    username: Option(String),
    revision: Int,
  )
}

pub type Overview {
  Overview(bot: Bot, channels: Int, allowed: Int, requests: Int)
}

/// What the manager needs to run a bot.
pub type Runnable {
  Runnable(id: String, token: String, enabled: Bool)
}

pub type Channel {
  Channel(
    channel_id: String,
    guild_id: Option(String),
    guild_name: Option(String),
    channel_name: Option(String),
    delivery: String,
    mentions_only: Bool,
  )
}

pub type Allowed =
  ledger_sql.AllowedRow

pub type Request =
  ledger_sql.RequestsRow

/// Changes a PATCH asks for; None keeps the stored value.
pub type Patch {
  Patch(
    name: Option(String),
    token: Option(String),
    owner_id: Option(String),
    enabled: Option(Bool),
  )
}

pub type Error {
  Invalid(String)
  NotFound
  SessionNotFound
  Exists
  Conflict
  Storage(String)
}

/// Refused DMs kept per bot; the oldest go first.
const request_limit = 50

/// Creates the Discord tables, after the inbox they refer to.
pub fn initialise(
  db: storage.Storage,
  inbox: input.Inbox,
) -> Result(Nil, String) {
  use _ <- result.try(inbox.initialise(db))
  storage.query(db, fn(connection) {
    use _ <- result.try(ledger_sql.initialise_schema(db: connection))
    use _ <- result.try(refs_sql.initialise_schema(db: connection))
    use _ <- result.try(memory_sql.initialise(connection))
    // A fresh install runs before the host creates sessions. Only existing
    // bots need an epoch backfilled from a previous database.
    use sessions <- result.try(memory_sql.untracked_bots(connection))
    list.try_each(sessions, memory_sql.seed_epoch(connection, _))
  })
}

fn stored_bot(
  id: String,
  session: String,
  name: String,
  owner_id: String,
  enabled: Int,
  application_id: Option(String),
  user_id: Option(String),
  username: Option(String),
  revision: Int,
  token: String,
) -> Bot {
  let application = case application_id {
    Some(_) -> application_id
    None -> token_user(token) |> option.from_result
  }
  Bot(
    id,
    session,
    name,
    owner_id,
    enabled == 1,
    application,
    user_id,
    username,
    revision,
  )
}

fn bot_from_row(row: bots_sql.BotRow) -> Bot {
  stored_bot(
    row.id,
    row.session,
    row.name,
    row.owner_id,
    row.enabled,
    row.application_id,
    row.user_id,
    row.username,
    row.revision,
    row.token,
  )
}

/// Every session's bots, for the human's Discord page.
fn overview_from_row(row: bots_sql.OverviewRow) -> Overview {
  Overview(
    stored_bot(
      row.id,
      row.session,
      row.name,
      row.owner_id,
      row.enabled,
      row.application_id,
      row.user_id,
      row.username,
      row.revision,
      row.token,
    ),
    row.channels,
    row.allowed,
    row.requests,
  )
}

pub fn list_all(db: storage.Storage) -> Result(List(Overview), Error) {
  storage.snapshot(db, bots_sql.list_all(db: _))
  |> result.map_error(Storage)
  |> result.map(list.map(_, overview_from_row))
}

pub fn overview(db: storage.Storage, id: String) -> Result(Overview, Error) {
  storage.snapshot(db, bots_sql.overview(db: _, id: id))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
  |> result.map(overview_from_row)
}

pub fn find(db: storage.Storage, id: String) -> Result(Bot, Error) {
  storage.snapshot(db, find_on(_, id))
}

fn find_on(connection: sqlight.Connection, id: String) -> Result(Bot, Error) {
  bots_sql.find(db: connection, id: id)
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
  |> result.map(bot_from_row)
}

/// The bot a session acts through.
pub fn for_session(db: storage.Storage, session: String) -> Result(Bot, Error) {
  storage.snapshot(db, bots_sql.for_session(db: _, session: session))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
  |> result.map(bot_from_row)
}

/// The enabled bots of `sessions`, each with the names of the channels it
/// sees.
pub fn armed(
  db: storage.Storage,
  sessions: List(String),
) -> Result(List(#(Bot, List(String))), String) {
  storage.snapshot(db, fn(connection) {
    use bots <- result.try(
      bots_sql.armed_bots(
        db: connection,
        sessions: json.to_string(json.array(sessions, json.string)),
      )
      |> result.map(list.map(_, bot_from_row)),
    )
    list.try_map(bots, fn(bot) {
      ledger_sql.armed(db: connection, id: bot.id)
      |> result.map(fn(channels) { #(bot, channels) })
    })
  })
}

/// Turns a session's bot off on this daemon, for a session that moved; its
/// name when it was still on.
pub fn retire(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  storage.query(db, ledger_sql.retire(db: _, session: session))
  |> albedo_sqlite.optional_first
}

/// Bots the manager keeps connected; a session still being imported has none.
pub fn runnable(db: storage.Storage) -> Result(List(Runnable), Error) {
  use bots <- result.try(
    storage.reading(db, ledger_sql.runnable(db: _))
    |> result.map(
      list.map(_, fn(row) {
        #(row.session, Runnable(row.id, row.token, row.enabled == 1))
      }),
    )
    |> result.map_error(Storage),
  )
  use importing <- result.map(
    sessions.importing(db, list.map(bots, fn(bot) { bot.0 }))
    |> result.map_error(Storage),
  )
  list.filter_map(bots, fn(bot) {
    case set.contains(importing, bot.0) {
      True -> Error(Nil)
      False -> Ok(bot.1)
    }
  })
}

pub fn create(
  db: storage.Storage,
  session: String,
  name: String,
  token: String,
  owner_id: String,
) -> Result(Bot, Error) {
  use _ <- result.try(validate_name(name))
  use _ <- result.try(validate_token(token))
  use _ <- result.try(validate_owner(owner_id))
  storage.query(db, fn(connection) {
    use standing <- result.try(
      sessions.standing_in(db, connection, session)
      |> result.map_error(Storage),
    )
    use existing <- result.try(
      ledger_sql.count_session_bots(db: connection, session: session)
      |> result.map_error(Storage)
      |> albedo_sqlite.optional_first
      |> result.map(option.unwrap(_, 0)),
    )
    case standing, existing {
      None, _ -> Error(SessionNotFound)
      _, 0 -> {
        let id = mail.new_id()
        use _ <- result.try(
          ledger_sql.insert_bot(
            db: connection,
            id: Some(id),
            session: session,
            name: name,
            token: token,
            owner_id: owner_id,
            created_at: Some(albedo_clock.system_ms()),
          )
          |> result.map_error(Storage),
        )
        find_on(connection, id)
      }
      _, _ -> Error(Exists)
    }
  })
}

/// One revision guards the whole edit. A new token is a new bot user, so
/// what READY recorded for the old one is cleared.
pub fn patch(
  db: storage.Storage,
  id: String,
  revision: Int,
  patch: Patch,
) -> Result(Bot, Error) {
  use _ <- result.try(check(patch.name, validate_name))
  use _ <- result.try(check(patch.token, validate_token))
  use _ <- result.try(check(patch.owner_id, validate_owner))
  storage.query(db, fn(connection) {
    use current <- result.try(find_on(connection, id))
    use _ <- result.try(case current.revision == revision {
      True -> Ok(Nil)
      False -> Error(Conflict)
    })
    use _ <- result.try(
      ledger_sql.update_bot(
        db: connection,
        name: patch.name,
        token: patch.token,
        owner_id: patch.owner_id,
        enabled: option.map(patch.enabled, fn(enabled) {
          case enabled {
            True -> 1
            False -> 0
          }
        }),
        id: id,
        revision: revision,
      )
      |> result.map_error(Storage),
    )
    find_on(connection, id)
  })
}

fn check(
  value: Option(a),
  validate: fn(a) -> Result(Nil, Error),
) -> Result(Nil, Error) {
  case value {
    Some(value) -> validate(value)
    None -> Ok(Nil)
  }
}

pub fn delete(
  db: storage.Storage,
  id: String,
  revision: Int,
) -> Result(Bot, Error) {
  storage.query(db, fn(connection) {
    use current <- result.try(find_on(connection, id))
    use _ <- result.try(case current.revision == revision {
      True -> Ok(Nil)
      False -> Error(Conflict)
    })
    ledger_sql.delete(db: connection, id: id)
    |> result.map_error(Storage)
    |> result.replace(current)
  })
}

/// What READY said the bot is.
pub fn record_identity(
  db: storage.Storage,
  id: String,
  user_id: String,
  username: String,
  application_id: Option(String),
) -> Result(Nil, Error) {
  storage.query(db, ledger_sql.record_identity(
    db: _,
    user_id: Some(user_id),
    username: Some(username),
    application_id: application_id,
    id: id,
  ))
  |> result.map_error(Storage)
}

fn channel_from_row(row: channels_sql.ChannelRow) -> Channel {
  Channel(
    row.channel_id,
    row.guild_id,
    row.guild_name,
    row.channel_name,
    row.delivery,
    row.mentions_only == 1,
  )
}

pub fn channels(
  db: storage.Storage,
  bot: String,
) -> Result(List(Channel), Error) {
  storage.snapshot(db, channels_sql.channels(db: _, bot: bot))
  |> result.map(list.map(_, channel_from_row))
  |> result.map_error(Storage)
}

/// The row a guild message in `channel` follows: its own, else its parent's
/// (a thread follows the channel it hangs off).
pub fn channel_config(
  connection: sqlight.Connection,
  bot: String,
  channel: String,
  parent: Option(String),
) -> Result(Option(Channel), String) {
  channels_sql.channel_config(
    db: connection,
    bot: bot,
    channel: channel,
    parent_channel: option.unwrap(parent, channel),
  )
  |> albedo_sqlite.optional_first
  |> result.map(option.map(_, channel_from_row))
}

/// "off" removes the row: no row means the bot does not see the channel.
pub fn set_channel(
  db: storage.Storage,
  bot: String,
  channel: Channel,
) -> Result(Nil, Error) {
  use _ <- result.try(case channel.delivery {
    "off" | "turn" | "tool" -> Ok(Nil)
    _ -> Error(Invalid("delivery must be off, turn or tool"))
  })
  use _ <- result.try(validate_snowflake(channel.channel_id, "channel id"))
  storage.query(db, fn(connection) {
    use _ <- result.try(find_on(connection, bot))
    case channel.delivery {
      "off" ->
        ledger_sql.delete_channel(
          db: connection,
          bot: bot,
          channel_id: channel.channel_id,
        )
        |> result.map_error(Storage)
      _ ->
        ledger_sql.upsert_channel(
          db: connection,
          bot: bot,
          channel_id: channel.channel_id,
          guild_id: channel.guild_id,
          guild_name: channel.guild_name,
          channel_name: channel.channel_name,
          delivery: channel.delivery,
          mentions_only: case channel.mentions_only {
            True -> 1
            False -> 0
          },
        )
        |> result.map_error(Storage)
    }
  })
}

pub fn allowed(
  db: storage.Storage,
  bot: String,
) -> Result(List(Allowed), Error) {
  storage.snapshot(db, ledger_sql.allowed(db: _, bot: bot))
  |> result.map_error(Storage)
}

/// Newest first.
pub fn requests(
  db: storage.Storage,
  bot: String,
) -> Result(List(Request), Error) {
  storage.snapshot(db, ledger_sql.requests(db: _, bot: bot))
  |> result.map_error(Storage)
}

/// Adds or renames an allowed person and drops their pending request. A
/// rename keeps when they were first added.
pub fn allow(
  db: storage.Storage,
  bot: String,
  user_id: String,
  name: Option(String),
) -> Result(Allowed, Error) {
  use _ <- result.try(validate_snowflake(user_id, "user id"))
  storage.query(db, fn(connection) {
    use _ <- result.try(find_on(connection, bot))
    use _ <- result.try(
      ledger_sql.upsert_allowed_user(
        db: connection,
        bot: bot,
        user_id: user_id,
        name: name,
        added_at: albedo_clock.system_ms(),
      )
      |> result.map_error(Storage),
    )
    use _ <- result.try(
      ledger_sql.dismiss(db: connection, bot: bot, user_id: user_id)
      |> result.map_error(Storage),
    )
    ledger_sql.read_allowed_user(db: connection, bot: bot, user_id: user_id)
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound)
  })
}

fn remove(
  db: storage.Storage,
  bot: String,
  delete: fn(sqlight.Connection) -> Result(List(String), String),
) -> Result(Nil, Error) {
  storage.query(db, fn(connection) {
    use _ <- result.try(find_on(connection, bot))
    delete(connection)
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound)
    |> result.replace(Nil)
  })
}

pub fn disallow(
  db: storage.Storage,
  bot: String,
  user_id: String,
) -> Result(Nil, Error) {
  remove(db, bot, ledger_sql.disallow(db: _, bot: bot, user_id: user_id))
}

pub fn dismiss(
  db: storage.Storage,
  bot: String,
  user_id: String,
) -> Result(Nil, Error) {
  remove(db, bot, ledger_sql.dismiss(db: _, bot: bot, user_id: user_id))
}

/// Whether `user_id` may DM the bot, and so be DMed by it.
pub fn whitelisted(
  connection: sqlight.Connection,
  bot: String,
  owner_id: String,
  user_id: String,
) -> Result(Bool, String) {
  case user_id == owner_id {
    True -> Ok(True)
    False ->
      ledger_sql.whitelisted(db: connection, bot: bot, user_id: user_id)
      |> result.map(fn(rows) { rows != [] })
  }
}

pub fn may_dm(
  db: storage.Storage,
  bot: Bot,
  user_id: String,
) -> Result(Bool, Error) {
  storage.snapshot(db, whitelisted(_, bot.id, bot.owner_id, user_id))
  |> result.map_error(Storage)
}

/// A refused DM: its sender joins the requests the human can allow, at most
/// `request_limit` per bot.
pub fn refuse(
  connection: sqlight.Connection,
  bot: String,
  user_id: String,
  username: String,
  content: String,
) -> Result(Nil, String) {
  use _ <- result.try(ledger_sql.upsert_access_request(
    db: connection,
    bot: bot,
    user_id: user_id,
    username: username,
    preview: scalars.take(content, 200),
    last_at: albedo_clock.system_ms(),
  ))
  ledger_sql.prune_access_requests(
    db: connection,
    bot: bot,
    request_limit: request_limit,
  )
}

pub fn note_sent(
  db: storage.Storage,
  bot: String,
  channel: String,
  message: String,
) -> Result(Nil, Error) {
  storage.query(db, ledger_sql.upsert_cursor(db: _, bot:, channel:, message:))
  |> result.map_error(Storage)
}

pub fn cursors(
  db: storage.Storage,
  bot: String,
) -> Result(List(#(String, String)), Error) {
  storage.snapshot(db, ledger_sql.cursors(db: _, bot: bot))
  |> result.map(list.map(_, fn(row) { #(row.channel_id, row.last_seen) }))
  |> result.map_error(Storage)
}

/// Channels the session may act in: configured ones, and channels a message
/// was delivered or sent in (threads under them, whitelisted DMs).
pub fn visible(
  db: storage.Storage,
  bot: String,
  channel: String,
) -> Result(Bool, Error) {
  storage.snapshot(db, fn(connection) {
    ledger_sql.visible(db: connection, bot: bot, channel: channel)
    |> result.map_error(Storage)
    |> albedo_sqlite.optional_first
    |> result.map(option.unwrap(_, 0))
  })
  |> result.map(fn(found) { found > 0 })
}

fn validate_name(name: String) -> Result(Nil, Error) {
  case string.trim(name) != "" && scalars.length(name) <= 64 {
    True -> Ok(Nil)
    False -> Error(Invalid("name must be 1–64 characters"))
  }
}

fn validate_token(token: String) -> Result(Nil, Error) {
  let parts = string.split(token, ".")
  case
    list.length(parts) == 3
    && list.all(parts, fn(part) { part != "" && ascii(part, token_characters) })
    && string.byte_size(token) <= 256
  {
    True -> Ok(Nil)
    False ->
      Error(Invalid(
        "token must be a bot token: three dot-separated parts from the developer portal's Bot page",
      ))
  }
}

const token_characters =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"

fn validate_owner(owner: String) -> Result(Nil, Error) {
  validate_snowflake(owner, "owner_id")
}

fn validate_snowflake(value: String, label: String) -> Result(Nil, Error) {
  let length = scalars.length(value)
  case length >= 17 && length <= 20 && ascii(value, "0123456789") {
    True -> Ok(Nil)
    False -> Error(Invalid(label <> " must be a Discord id of 17–20 digits"))
  }
}

fn ascii(text: String, allowed: String) -> Bool {
  text |> string.to_graphemes |> list.all(string.contains(allowed, _))
}

/// The bot user id a token carries in its first segment, as unpadded
/// base64url digits.
fn token_user(token: String) -> Result(String, Nil) {
  let first = case string.split_once(token, ".") {
    Ok(#(first, _)) -> first
    Error(Nil) -> token
  }
  use bytes <- result.try(bit_array.base64_url_decode(first))
  use id <- result.try(bit_array.to_string(bytes))
  case id != "" && list.all(string.to_graphemes(id), is_digit) {
    True -> Ok(id)
    False -> Error(Nil)
  }
}

fn is_digit(grapheme: String) -> Bool {
  string.contains("0123456789", grapheme)
}
