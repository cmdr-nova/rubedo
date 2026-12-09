//// Which channels a bot shows itself typing in: those whose messages its
//// session's running turn has read, until the turn ends or the bot sends
//// there. Discord drops the indicator about ten seconds after each request,
//// or when the bot sends, so a shown channel is asked again every
//// `refresh_ms` while the turn runs.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/list

pub const refresh_ms = 7000

pub opaque type Typing {
  Typing(
    /// Letters posted for the session, by id, with their channel, until a
    /// turn reads them.
    unread: Dict(String, String),
    running: Bool,
    /// Channels shown typing, with when the indicator was last requested.
    shown: Dict(String, Int),
  )
}

pub fn new() -> Typing {
  Typing(dict.new(), False, dict.new())
}

pub fn posted(typing: Typing, letter: String, channel: String) -> Typing {
  Typing(..typing, unread: dict.insert(typing.unread, letter, channel))
}

pub fn started(typing: Typing) -> Typing {
  Typing(..typing, running: True)
}

pub fn ended(typing: Typing) -> Typing {
  Typing(..typing, running: False, shown: dict.new())
}

/// The bot sent in `channel`, which ends its indicator there.
pub fn sent(typing: Typing, channel: String) -> Typing {
  Typing(..typing, shown: dict.delete(typing.shown, channel))
}

/// While a turn runs, the unread letters that `waiting` no longer names were
/// read by it and show their channels; answers the channels whose indicator
/// is due at `now`, stamped as requested. `waiting` is asked only then.
pub fn due(
  typing: Typing,
  waiting: fn(List(String)) -> List(String),
  now: Int,
) -> #(Typing, List(String)) {
  use <- bool.guard(when: !typing.running, return: #(typing, []))
  let waiting = case dict.is_empty(typing.unread) {
    True -> []
    False -> waiting(dict.keys(typing.unread))
  }
  let #(still, read) =
    dict.to_list(typing.unread)
    |> list.partition(fn(entry) { list.contains(waiting, entry.0) })
  let shown =
    list.fold(read, typing.shown, fn(shown, entry) {
      case dict.has_key(shown, entry.1) {
        True -> shown
        False -> dict.insert(shown, entry.1, now - refresh_ms)
      }
    })
  let channels =
    dict.filter(shown, fn(_, last) { now - last >= refresh_ms })
    |> dict.keys
  let shown =
    list.fold(channels, shown, fn(shown, channel) {
      dict.insert(shown, channel, now)
    })
  #(Typing(unread: dict.from_list(still), running: True, shown:), channels)
}
