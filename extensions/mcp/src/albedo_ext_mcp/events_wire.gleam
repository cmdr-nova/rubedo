//// Poll-only wire for the MCP Events extension (identifier
//// `io.modelcontextprotocol/events`, protocol 2026-07-28 and later), pinned
//// to the beta specification in
//// modelcontextprotocol/ext-events `specification/beta/events/events.mdx`
//// (c77b843). A descriptor is read with `events/list` and one subscription is
//// polled with `events/poll`; push streams and webhooks are out of scope.
////
//// Types stay typed inside the extension: JSON is decoded at this boundary
//// only, every list of text the server sends is bounded before it is kept, and
//// a server that speaks an older revision, or does not advertise the
//// extension, is refused rather than asked.

import albedo_clock
import albedo_env/log
import albedo_ext_mcp/client
import albedo_ext_mcp/param_headers
import albedo_model
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// The extension identifier a client declares and a server advertises.
pub const identifier = client.events_extension

/// Descriptors one `events/list` may keep.
pub const max_descriptors = 256

/// Pages an `events/list` may take before its cursor is not believed.
pub const max_pages = 16

/// The `maxEvents` every `events/poll` asks for.
pub const max_events = 50

/// The largest `events/poll` result, in bytes of its JSON text.
pub const max_response_bytes = 262_144

const max_name_bytes = 256

const max_description_bytes = 4096

const max_event_id_bytes = 4096

const max_cursor_bytes = 4096

const max_timestamp_bytes = 128

const poll_mode = "poll"

const default_poll_ms = 30_000

/// One event type a server offers. Untrusted: every string is bounded, and
/// the schemas are the server's native JSON-compatible values.
pub type Descriptor {
  Descriptor(
    name: String,
    description: String,
    delivery: List(String),
    input_schema: Dynamic,
    payload_schema: Dynamic,
  )
}

/// One event occurrence a poll returned.
pub type Occurrence {
  Occurrence(event_id: String, name: String, timestamp: String, data: Dynamic)
}

/// One poll result. `cursor` is the position to pass to the next poll, None
/// when the event type does not support replay.
pub type Batch {
  Batch(
    events: List(Occurrence),
    cursor: Option(String),
    truncated: Bool,
    has_more: Bool,
    next_poll_ms: Int,
  )
}

/// The settings object of an advertised Events extension, or why this server
/// cannot be asked for events. A modern server is required: the extension
/// relies on per-request capabilities, which older revisions do not have.
pub fn support(connection: client.Client) -> Result(Dynamic, client.Failure) {
  case client.modern(connection) {
    False ->
      Error(client.Invalid(
        "the MCP server speaks a revision without extension negotiation",
      ))
    True ->
      case client.extension(connection, identifier) {
        Some(settings) ->
          case is_object(settings) {
            True -> Ok(settings)
            False ->
              Error(client.Invalid(
                "the MCP server's Events extension settings are not an object",
              ))
          }
        None ->
          Error(client.Invalid(
            "the MCP server does not advertise the Events extension",
          ))
      }
  }
}

/// Whether this server can be asked for events.
pub fn supports(connection: client.Client) -> Bool {
  result.is_ok(support(connection))
}

/// Whether the server declared that its event types can change
/// (`extensions["io.modelcontextprotocol/events"].listChanged`).
pub fn list_changed(settings: Dynamic) -> Bool {
  decode.run(settings, decode.at(["listChanged"], decode.bool)) == Ok(True)
}

/// Every event type the server lists, with `nextCursor` followed for at most
/// `max_pages` pages and `max_descriptors` descriptors. `timeout` bounds the
/// whole listing, not each page, so a server that keeps paging cannot hold
/// the caller for many call timeouts. A descriptor whose `x-mcp-header`
/// annotations are invalid is left out, as the extension requires of a
/// Streamable HTTP client, and a descriptor that names no delivery mode is a
/// malformed answer.
pub fn list(
  connection: client.Client,
  timeout: Int,
) -> Result(List(Descriptor), client.Failure) {
  use _ <- result.try(support(connection))
  pages(connection, deadline(timeout), None, [], 0, 0)
}

/// The last monotonic instant a whole operation may run until. The budget
/// goes through the clock's scale so a test that speeds timers up speeds this
/// up too.
fn deadline(timeout: Int) -> Int {
  albedo_clock.monotonic_ms() + albedo_clock.delay_ms(int.max(timeout, 0))
}

/// What is left of the deadline, in the real milliseconds the client's own
/// waits are scaled from by `albedo_clock.delay_ms`.
fn remaining(until: Int) -> Result(Int, client.Failure) {
  let left = until - albedo_clock.monotonic_ms()
  case left > 0 {
    True -> Ok(left * int.max(albedo_clock.scale(), 1))
    False -> Error(client.Timeout)
  }
}

fn pages(
  connection: client.Client,
  until: Int,
  cursor: Option(String),
  collected: List(Descriptor),
  page_count: Int,
  bytes: Int,
) -> Result(List(Descriptor), client.Failure) {
  let params = case cursor {
    None -> "{}"
    Some(cursor) ->
      json.object([#("cursor", json.string(cursor))]) |> json.to_string
  }
  use left <- result.try(remaining(until))
  // Every events request declares that the client understands the extension.
  use answer <- result.try(client.request_with_extensions(
    connection,
    "events/list",
    params,
    [],
    [identifier],
    left,
  ))
  // The whole listing, pages included, may keep at most 256 KiB of answers.
  let bytes = bytes + encoded_size(answer)
  use _ <- result.try(case bytes <= max_response_bytes {
    True -> Ok(Nil)
    False ->
      Error(client.Invalid("events/list answered with more than 256 KiB"))
  })
  use page <- result.try(decoded_list(answer))
  let collected = list.append(collected, page.0)
  case list.length(collected) > max_descriptors {
    True ->
      Error(client.Invalid("events/list listed more than 256 event types"))
    False ->
      case page.1 {
        None -> unique(collected)
        Some(_) if page_count + 1 >= max_pages ->
          Error(client.Invalid("events/list paginated past 16 pages"))
        Some(next) ->
          pages(connection, until, Some(next), collected, page_count + 1, bytes)
      }
  }
}

/// A listed name identifies one event type: a repeated one would make its
/// `x-mcp-header` binding ambiguous.
fn unique(
  descriptors: List(Descriptor),
) -> Result(List(Descriptor), client.Failure) {
  case unique_names(descriptors, set.new()) {
    True -> Ok(descriptors)
    False -> Error(client.Invalid("events/list listed an event type twice"))
  }
}

fn unique_names(descriptors: List(Descriptor), seen: Set(String)) -> Bool {
  case descriptors {
    [] -> True
    [descriptor, ..rest] ->
      case set.contains(seen, descriptor.name) {
        True -> False
        False -> unique_names(rest, set.insert(seen, descriptor.name))
      }
  }
}

/// One page: its descriptors and the cursor for the next page.
fn decoded_list(
  answer: Dynamic,
) -> Result(#(List(Descriptor), Option(String)), client.Failure) {
  use _ <- result.try(complete("events/list", answer))
  let decoder = {
    use events <- decode.field("events", decode.list(decode.dynamic))
    use next <- decode.optional_field(
      "nextCursor",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(events, next))
  }
  use page <- result.try(
    decode.run(answer, decoder)
    |> result.replace_error(client.Invalid("events/list returned no events")),
  )
  use next <- result.try(case page.1 {
    None -> Ok(None)
    Some(cursor) -> cursor_value("events/list nextCursor", cursor)
  })
  use descriptors <- result.try(fold_descriptors(page.0, []))
  Ok(#(descriptors, next))
}

/// The result must be a standard `Result` that says it is complete; a
/// partial or input-required result is not an answer this client can use.
fn complete(method: String, answer: Dynamic) -> Result(Nil, client.Failure) {
  case decode.run(answer, decode.at(["resultType"], decode.string)) {
    Ok("complete") -> Ok(Nil)
    Ok(other) -> Error(client.Invalid(method <> " was not complete: " <> other))
    Error(_) ->
      Error(client.Invalid(method <> " did not say resultType complete"))
  }
}

/// A descriptor with the poll wire's needs: a bounded name, a bounded
/// description, at least one of the three delivery modes, and annotations a
/// poll can mirror. A descriptor whose `x-mcp-header` annotations are invalid
/// is left out with a warning, as the extension asks of a Streamable HTTP
/// client; a name or delivery list that cannot name an event type is a
/// malformed answer.
fn descriptor(value: Dynamic) -> Result(Option(Descriptor), client.Failure) {
  let decoder = {
    use name <- decode.field("name", decode.string)
    use description <- decode.optional_field("description", "", decode.string)
    use delivery <- decode.field("delivery", decode.list(decode.string))
    use input <- decode.field("inputSchema", decode.dynamic)
    use payload <- decode.field("payloadSchema", decode.dynamic)
    decode.success(#(name, description, delivery, input, payload))
  }
  case decode.run(value, decoder) {
    Error(_) ->
      Error(client.Invalid("events/list returned a malformed event type"))
    Ok(#(name, description, delivery, input, payload)) -> {
      use _ <- result.try(
        case name != "" && string.byte_size(name) <= max_name_bytes {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid("events/list returned an unusable event name"))
        },
      )
      use _ <- result.try(case is_schema(input) && is_schema(payload) {
        True -> Ok(Nil)
        False ->
          Error(client.Invalid(
            "events/list returned an event type whose schemas are not objects or booleans",
          ))
      })
      use modes <- result.try(modes(delivery))
      case param_headers.parse(input) {
        Error(Nil) -> {
          log.warning(
            "MCP Events: event type "
            <> name
            <> " has an invalid x-mcp-header and is left out",
          )
          Ok(None)
        }
        Ok(_) ->
          Ok(
            Some(Descriptor(
              name:,
              description: bounded(description, max_description_bytes),
              delivery: modes,
              input_schema: input,
              payload_schema: payload,
            )),
          )
      }
    }
  }
}

/// The delivery modes a descriptor offers, which the extension defines as a
/// non-empty subset of `poll`, `push` and `webhook`. An unknown or repeated
/// mode is a malformed descriptor, not one to quietly narrow.
fn modes(delivery: List(String)) -> Result(List(String), client.Failure) {
  let known =
    list.all(delivery, fn(mode) {
      list.contains([poll_mode, "push", "webhook"], mode)
    })
  case delivery, known && list.unique(delivery) == delivery {
    [], _ ->
      Error(client.Invalid(
        "events/list returned an event type with no delivery mode",
      ))
    _, True -> Ok(delivery)
    _, False ->
      Error(client.Invalid(
        "events/list returned an event type with an unusable delivery list",
      ))
  }
}

/// Whether a descriptor can be polled at all.
pub fn pollable(descriptor: Descriptor) -> Bool {
  list.contains(descriptor.delivery, poll_mode)
}

/// One `events/poll` for `descriptor`: the first with `cursor` None
/// bootstraps the subscription, and each later one passes the cursor the
/// previous batch returned. `max_age_ms` bounds replay. A descriptor that
/// does not offer poll, or whose arguments do not fit its `inputSchema`'s
/// mirrored headers, is refused before the request is sent.
pub fn poll(
  connection: client.Client,
  descriptor: Descriptor,
  arguments: Dynamic,
  cursor: Option(String),
  max_age_ms: Option(Int),
  timeout: Int,
) -> Result(Batch, client.Failure) {
  use _ <- result.try(support(connection))
  use _ <- result.try(
    case
      pollable(descriptor)
      && string.byte_size(descriptor.name) <= max_name_bytes
    {
      True -> Ok(Nil)
      False ->
        Error(client.Invalid(
          "the event type cannot be polled: " <> descriptor.name,
        ))
    },
  )
  use headers <- result.try(case param_headers.parse(descriptor.input_schema) {
    Ok(headers) -> Ok(headers)
    Error(Nil) ->
      Error(client.Invalid(
        "the event type " <> descriptor.name <> " has an invalid x-mcp-header",
      ))
  })
  let headers = param_headers.values(headers, arguments)
  let arguments = case is_object(arguments) {
    True -> arguments
    False -> dynamic.properties([])
  }
  let fields = [
    #("name", json.string(descriptor.name)),
    #("arguments", encode(arguments)),
    #("cursor", case cursor {
      None -> json.null()
      Some(cursor) -> json.string(cursor)
    }),
    #("maxEvents", json.int(max_events)),
  ]
  let fields = case max_age_ms {
    None -> fields
    Some(age) -> list.append(fields, [#("maxAgeMs", json.int(int.max(age, 0)))])
  }
  let params = json.object(fields) |> json.to_string
  use answer <- result.try(client.request_with_extensions(
    connection,
    "events/poll",
    params,
    headers,
    [identifier],
    timeout,
  ))
  use _ <- result.try(case encoded_size(answer) <= max_response_bytes {
    True -> Ok(Nil)
    False -> Error(client.Invalid("events/poll returned more than 256 KiB"))
  })
  use batch <- result.try(batch(answer))
  // A poll carries one subscription, so every occurrence must be its type.
  // A batch that mixes them is a malformed answer, not one to keep polling.
  case list.all(batch.events, fn(event) { event.name == descriptor.name }) {
    True -> Ok(batch)
    False ->
      Error(client.Invalid(
        "events/poll returned an occurrence of another event type",
      ))
  }
}

fn batch(answer: Dynamic) -> Result(Batch, client.Failure) {
  use _ <- result.try(complete("events/poll", answer))
  let decoder = {
    use events <- decode.field("events", decode.list(decode.dynamic))
    use cursor <- decode.optional_field(
      "cursor",
      None,
      decode.optional(decode.string),
    )
    use truncated <- decode.optional_field("truncated", False, decode.bool)
    use has_more <- decode.optional_field("hasMore", False, decode.bool)
    use next_poll_ms <- decode.optional_field(
      "nextPollMs",
      default_poll_ms,
      decode.int,
    )
    decode.success(#(events, cursor, truncated, has_more, next_poll_ms))
  }
  use page <- result.try(
    decode.run(answer, decoder)
    |> result.replace_error(client.Invalid("events/poll returned no events")),
  )
  use occurrences <- result.try(case list.length(page.0) > max_events {
    True -> Error(client.Invalid("events/poll returned more than 50 events"))
    False -> list.try_map(page.0, occurrence)
  })
  use next <- result.try(case page.1 {
    None -> Ok(None)
    Some(cursor) -> cursor_value("events/poll cursor", cursor)
  })
  Ok(Batch(
    events: occurrences,
    cursor: next,
    truncated: page.2,
    has_more: page.3,
    next_poll_ms: int.max(page.4, 0),
  ))
}

/// One occurrence: `eventId`, `name`, `timestamp` and `data` are required, and
/// `data` is an object, as the extension's occurrence table says.
fn occurrence(value: Dynamic) -> Result(Occurrence, client.Failure) {
  let decoder = {
    use event_id <- decode.field("eventId", decode.string)
    use name <- decode.field("name", decode.string)
    use timestamp <- decode.field("timestamp", decode.string)
    use data <- decode.field("data", decode.dynamic)
    decode.success(#(event_id, name, timestamp, data))
  }
  case decode.run(value, decoder) {
    Error(_) ->
      Error(client.Invalid("events/poll returned a malformed occurrence"))
    Ok(#(event_id, name, timestamp, data)) -> {
      use _ <- result.try(
        case
          event_id != "" && string.byte_size(event_id) <= max_event_id_bytes
        {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid("events/poll returned an unusable eventId"))
        },
      )
      use _ <- result.try(
        case name != "" && string.byte_size(name) <= max_name_bytes {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid("events/poll returned an unusable event name"))
        },
      )
      use _ <- result.try(
        case
          timestamp != ""
          && string.byte_size(timestamp) <= max_timestamp_bytes
          && result.is_ok(albedo_clock.parse_rfc3339(timestamp))
        {
          True -> Ok(Nil)
          False ->
            Error(client.Invalid("events/poll returned an unusable timestamp"))
        },
      )
      use _ <- result.try(case is_object(data) {
        True -> Ok(Nil)
        False ->
          Error(client.Invalid(
            "events/poll returned occurrence data that is not an object",
          ))
      })
      Ok(Occurrence(event_id:, name:, timestamp:, data:))
    }
  }
}

/// What a failure says, for a caller that turns it into a tool or RPC error.
/// A server-reported rejection keeps its code and message.
pub fn failure_text(failure: client.Failure) -> String {
  case failure {
    client.Rejected(code, message) ->
      "the MCP server refused the request ("
      <> int.to_string(code)
      <> "): "
      <> message
    client.Invalid(reason) -> "the MCP server answered unusably: " <> reason
    client.Timeout -> "the MCP server did not answer in time"
    client.Lost(reason) -> "the MCP connection was lost: " <> reason
    client.Unauthorized(reason) ->
      "the MCP server requires a sign-in: " <> reason
  }
}

/// JSON Schema permits object schemas and the boolean accept/refuse schemas.
fn is_schema(value: Dynamic) -> Bool {
  is_object(value) || result.is_ok(decode.run(value, decode.bool))
}

fn is_object(value: Dynamic) -> Bool {
  decode.run(value, decode.dict(decode.string, decode.dynamic)) |> result.is_ok
}

fn encode(value: Dynamic) -> json.Json {
  albedo_model.encode_value(value)
}

fn encoded_size(value: Dynamic) -> Int {
  encode(value) |> json.to_string |> string.byte_size
}

/// The longest prefix of `value` that is at most `limit` bytes and ends on a
/// character boundary.
fn bounded(value: String, limit: Int) -> String {
  case string.byte_size(value) <= limit {
    True -> value
    False -> byte_prefix(value, limit)
  }
}

fn byte_prefix(value: String, limit: Int) -> String {
  case limit <= 0 {
    True -> ""
    False ->
      case
        bit_array.slice(bit_array.from_string(value), 0, limit)
        |> result.try(bit_array.to_string)
      {
        Ok(prefix) -> prefix
        // The cut fell inside a character: take one byte less.
        Error(Nil) -> byte_prefix(value, limit - 1)
      }
  }
}

/// A cursor the client may pass back. An empty or oversized one is refused
/// rather than dropped: None would silently restart from now.
fn cursor_value(
  what: String,
  cursor: String,
) -> Result(Option(String), client.Failure) {
  case cursor != "" && string.byte_size(cursor) <= max_cursor_bytes {
    True -> Ok(Some(cursor))
    False ->
      Error(client.Invalid("the MCP server answered with an unusable " <> what))
  }
}

/// Each page's descriptors, keeping the ones the server listed and dropping
/// one whose annotations a poll could not mirror.
fn fold_descriptors(
  values: List(Dynamic),
  collected: List(Descriptor),
) -> Result(List(Descriptor), client.Failure) {
  case values {
    [] -> Ok(collected)
    [value, ..rest] ->
      case descriptor(value) {
        Ok(Some(found)) -> fold_descriptors(rest, [found, ..collected])
        Ok(None) -> fold_descriptors(rest, collected)
        Error(failure) -> Error(failure)
      }
  }
}
