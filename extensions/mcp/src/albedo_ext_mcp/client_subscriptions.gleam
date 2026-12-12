//// The `subscriptions/listen` requests one MCP connection holds (2026-07-28
//// basic/patterns/subscriptions): which of them a notification was sent on,
//// what the server agreed to send on each, and what becomes of one that
//// ends or goes unacknowledged. `client` owns the connection, so it opens
//// them and carries out the `Step`s these return.

import albedo_env/log
import albedo_ext_mcp/client_protocol.{type Era, Modern}
import albedo_ext_mcp/jsonrpc.{type Incoming, type Rejection}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string

/// The `_meta` key naming the `subscriptions/listen` request a notification
/// belongs to.
const subscription_key = "io.modelcontextprotocol/subscriptionId"

/// The notification a server sends first on each subscription, naming what
/// it agreed to send.
const acknowledgement = "notifications/subscriptions/acknowledged"

/// What the client does next for its subscriptions.
pub type Step {
  /// Tell the server this client cancelled request `id`.
  Cancel(id: Int, reason: String)
  /// Close the list-change stream, if one is open, and ask for the list
  /// changes again: the `failures`th attempt in a row.
  Relist(failures: Int)
}

/// The open `subscriptions/listen` requests, by id.
pub opaque type Subscriptions {
  Subscriptions(open: Dict(Int, Subscription))
}

/// One open `subscriptions/listen` request. Its response, the server's
/// cancellation, or over HTTP the end of its stream ends it.
type Subscription {
  /// The list changes `on_change` and `on_events_change` hear of, as the
  /// filter flags it asked for.
  Lists(asked: List(String), acknowledged: Bool)
}

/// What a notification's `_meta` says of the subscription it was sent on.
type Correlation {
  /// It names none, as a server older than 2026-07-28 sends it.
  Untagged
  /// It names something that is not a request id.
  Malformed
  /// It names a request this client holds no subscription for: one it
  /// never opened, or one that ended.
  Unheld
  Held(id: Int, subscription: Subscription)
}

pub fn new() -> Subscriptions {
  Subscriptions(dict.new())
}

/// Holds list-change subscription `id`, asking for the filter flags `asked`,
/// in place of the one before it.
pub fn listing(
  subscriptions: Subscriptions,
  id: Int,
  asked: List(String),
) -> Subscriptions {
  let open = lists_closed(subscriptions).open
  Subscriptions(dict.insert(open, id, Lists(asked, False)))
}

/// Drops the list-change subscription, whose stream ended. It is the only
/// kind a client holds, so none is left.
pub fn lists_closed(_subscriptions: Subscriptions) -> Subscriptions {
  new()
}

/// Whether `message` is a notification to drop as sent on no subscription
/// of this client's. Over stdio every subscription shares the channel, so
/// the id in `_meta` is what tells them apart (2026-07-28
/// basic/transports/stdio), and a 2026-07-28 server stamps it on every
/// notification a subscription delivers (basic/patterns/subscriptions,
/// "Receiving Notifications"). Such a notification is dropped when it names
/// no subscription, a malformed or unheld one, or one that did not ask for
/// its type ("Opening a Stream"). A server older than 2026-07-28 names none.
pub fn foreign(
  subscriptions: Subscriptions,
  era: Option(Era),
  message: Incoming,
) -> Bool {
  case message {
    jsonrpc.Notification(method, params) ->
      case correlation(subscriptions, params), era {
        Held(_, subscription), _ -> !requested(subscription, method)
        Malformed, _ | Unheld, _ -> True
        Untagged, Some(Modern(_)) -> delivered(method)
        Untagged, _ -> False
      }
    _ -> False
  }
}

/// What `params` says of the subscription its notification was sent on.
fn correlation(subscriptions: Subscriptions, params: Dynamic) -> Correlation {
  case
    decode.run(params, decode.at(["_meta", subscription_key], decode.dynamic))
  {
    Error(_) -> Untagged
    Ok(named) ->
      case decode.run(named, decode.int), decode.run(named, decode.string) {
        Ok(id), _ -> held(subscriptions, id)
        _, Ok(_) -> Unheld
        Error(_), Error(_) -> Malformed
      }
  }
}

fn held(subscriptions: Subscriptions, id: Int) -> Correlation {
  case dict.get(subscriptions.open, id) {
    Ok(subscription) -> Held(id, subscription)
    Error(Nil) -> Unheld
  }
}

/// Whether a subscription delivers notifications of `method`: its
/// acknowledgement and the types its filter asked for.
fn delivered(method: String) -> Bool {
  method == acknowledgement || result.is_ok(filter_flag(method))
}

/// Whether `subscription` asked for notifications of `method`.
fn requested(subscription: Subscription, method: String) -> Bool {
  case subscription, filter_flag(method) {
    _, _ if method == acknowledgement -> True
    Lists(asked, _), Ok(flag) -> list.contains(asked, flag)
    _, Error(Nil) -> False
  }
}

/// The `subscriptions/listen` filter flag that asks for notifications of
/// `method`.
fn filter_flag(method: String) -> Result(String, Nil) {
  case method {
    "notifications/tools/list_changed" -> Ok("toolsListChanged")
    "notifications/resources/list_changed" -> Ok("resourcesListChanged")
    "notifications/prompts/list_changed" -> Ok("promptsListChanged")
    "notifications/events/list_changed" -> Ok("eventsListChanged")
    _ -> Error(Nil)
  }
}

/// Reads what a server agreed to send on one of this client's subscriptions
/// (2026-07-28 basic/patterns/subscriptions, "Acknowledgment"). A list
/// change it left out is one it does not send; nothing waits on one, so the
/// gap is logged, not failed.
pub fn acknowledged(
  subscriptions: Subscriptions,
  params: Dynamic,
) -> #(Subscriptions, List(Step)) {
  let agreed = agreed(params)
  case correlation(subscriptions, params) {
    Held(id, Lists(asked, _)) -> {
      let honoured = fn(flag) {
        dict.get(agreed, flag)
        |> result.try(fn(value) {
          decode.run(value, decode.bool) |> result.replace_error(Nil)
        })
        == Ok(True)
      }
      case list.filter(asked, fn(flag) { !honoured(flag) }) {
        [] -> Nil
        missing ->
          log.debug(
            "MCP subscription "
            <> int.to_string(id)
            <> " left out "
            <> string.join(missing, ", "),
          )
      }
      #(held_open(subscriptions, id, Lists(asked, True)), [])
    }
    _ -> #(subscriptions, [])
  }
}

/// The notification types an acknowledgement says the server agreed to send.
fn agreed(params: Dynamic) -> Dict(String, Dynamic) {
  decode.run(
    params,
    decode.at(["notifications"], decode.dict(decode.string, decode.dynamic)),
  )
  |> result.unwrap(dict.new())
}

fn held_open(
  subscriptions: Subscriptions,
  id: Int,
  subscription: Subscription,
) -> Subscriptions {
  Subscriptions(dict.insert(subscriptions.open, id, subscription))
}

/// The answer to request `id`, when it is a `subscriptions/listen` this
/// client holds: a result is the server closing it on purpose (2026-07-28
/// basic/patterns/subscriptions, "Graceful Closure"), an error its refusal.
pub fn answered(
  subscriptions: Subscriptions,
  id: Int,
  outcome: Result(Dynamic, Rejection),
) -> #(Subscriptions, List(Step)) {
  case outcome {
    Ok(_) -> ended(subscriptions, id, "the server closed it")
    Error(_) -> ended(subscriptions, id, "the server refused it")
  }
}

/// A server's `notifications/cancelled`, which a stdio server sends only to
/// tear down a subscription it holds (2026-07-28 schema,
/// CancelledNotification).
pub fn cancelled(
  subscriptions: Subscriptions,
  params: Dynamic,
) -> #(Subscriptions, List(Step)) {
  case decode.run(params, decode.at(["requestId"], decode.int)) {
    Ok(id) -> ended(subscriptions, id, "the server cancelled it")
    Error(_) -> #(subscriptions, [])
  }
}

/// The server's word that subscription `id` ended. It is not opened again,
/// unlike a stream that drops.
fn ended(
  subscriptions: Subscriptions,
  id: Int,
  reason: String,
) -> #(Subscriptions, List(Step)) {
  case dict.get(subscriptions.open, id) {
    Error(Nil) -> #(subscriptions, [])
    Ok(Lists(..)) -> {
      log.debug(
        "MCP subscription " <> int.to_string(id) <> " ended: " <> reason,
      )
      #(Subscriptions(dict.delete(subscriptions.open, id)), [])
    }
  }
}

/// Subscription `id`, the `failures`th attempt in a row, should have been
/// acknowledged by now: a server sends that first (2026-07-28
/// basic/patterns/subscriptions, "Acknowledgment"), and a request that never
/// completes would hold its stream for good ("Implementations SHOULD
/// establish timeouts for all sent requests", basic/patterns/cancellation).
/// One still unacknowledged is cancelled and asked for again.
pub fn overdue(
  subscriptions: Subscriptions,
  id: Int,
  failures: Int,
) -> #(Subscriptions, List(Step)) {
  case dict.get(subscriptions.open, id) {
    Ok(Lists(acknowledged: False, ..)) -> {
      log.warning(
        "MCP subscription "
        <> int.to_string(id)
        <> " was not acknowledged in time",
      )
      #(Subscriptions(dict.delete(subscriptions.open, id)), [
        Cancel(id, "not acknowledged"),
        Relist(failures + 1),
      ])
    }
    _ -> #(subscriptions, [])
  }
}
