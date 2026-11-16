//// Session SSE ownership: replay cursors, durable resets, and delivery acknowledgement.

import albedo/daemon/http_session_resource
import albedo/daemon/http_stream
import albedo/daemon/refusal
import albedo/daemon/session
import albedo/harness/sdk/http_api as sdk_http_api
import albedo/harness/sdk/store
import albedo_clock
import albedo_protect
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

type StreamMessage {
  StreamWake
  StreamTick
}

type State {
  State(
    secret: String,
    ledger: store.Store,
    worker: session.Session,
    subject: Subject(StreamMessage),
    cursor: session.Cursor,
    initial: Option(String),
    tail: Int,
    writer: http_stream.Writer,
  )
}

fn session_batch(
  secret: String,
  ledger: store.Store,
  page: session.Page,
  after: Option(session.Cursor),
  tail: Int,
) -> Result(String, sdk_http_api.Failure) {
  let events = page.events
  let fields = [
    #("generation", json.string(page.cursor.generation)),
    #("cursor", json.int(page.cursor.sequence)),
  ]
  let batch = case page.snapshot {
    None ->
      Ok(
        json.object([
          #("events", json.array(events, fn(value) { value })),
          ..fields
        ]),
      )
    Some(capture) -> {
      use snapshot <- result.try(http_session_resource.encode(
        secret,
        ledger,
        capture,
        tail,
      ))
      let reason = case after {
        None -> "initial"
        Some(cursor) if cursor.generation != page.cursor.generation ->
          "generation_changed"
        _ -> "replay_unavailable"
      }
      let reset =
        json.object([
          #("type", json.string("reset")),
          #("data", json.object([#("reason", json.string(reason))])),
        ])
      Ok(
        json.object([
          #("snapshot", snapshot),
          #("events", json.array([reset, ..events], fn(value) { value })),
          ..fields
        ]),
      )
    }
  }
  use batch <- result.try(result.map(batch, json.to_string))
  case string.byte_size(batch) <= sdk_http_api.response_limit - 1024 {
    True -> Ok(batch)
    False ->
      Error(sdk_http_api.Failure(
        503,
        "snapshot_too_large",
        "captured session exceeds the response budget",
      ))
  }
}

/// Read a replay batch; a stopped session has no next batch.
pub fn read_batch(
  secret: String,
  ledger: store.Store,
  worker: session.Session,
  after: Option(session.Cursor),
  tail: Int,
) -> Result(Option(#(session.Page, String)), sdk_http_api.Failure) {
  case albedo_protect.attempt(fn() { session.read(worker, after) }) {
    Error(_) -> Ok(None)
    Ok(read) -> {
      use page <- result.try(result.map_error(read, refusal.failure))
      use batch <- result.try(session_batch(secret, ledger, page, after, tail))
      Ok(Some(#(page, batch)))
    }
  }
}

pub fn watch(worker: session.Session, key: String, notify: fn() -> Nil) -> Nil {
  session.watch(worker, process.self(), key, notify)
}

pub fn acknowledge(
  worker: session.Session,
  key: String,
  cursor: session.Cursor,
  wake: Bool,
) -> Nil {
  session.consumed(worker, process.self(), key, cursor, wake)
}

pub fn close(worker: session.Session, key: String) -> Nil {
  session.unwatch(worker, process.self(), key)
}

pub fn attach(
  secret: String,
  ledger: store.Store,
  worker: session.Session,
  tail: Int,
  after: Option(session.Cursor),
  req: request.Request(mist.Connection),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use _ <- result.try(http_stream.configure(req.body))
  use first <- result.try(read_batch(secret, ledger, worker, after, tail))
  use #(page, initial) <- result.try(option.to_result(
    first,
    refusal.unavailable("session stopped"),
  ))
  let coded = http_stream.coded(req)
  Ok(mist.chunked(
    req,
    http_stream.response(req, coded),
    fn(subject) {
      watch(worker, "", fn() { process.send(subject, StreamWake) })
      process.send(subject, StreamWake)
      let _ = albedo_clock.send_after(subject, 5000, StreamTick)
      State(
        secret,
        ledger,
        worker,
        subject,
        page.cursor,
        Some(initial),
        tail,
        http_stream.writer(req, coded),
      )
    },
    session_stream_loop,
  ))
}

pub fn failure_batch(
  cursor: session.Cursor,
  failure: sdk_http_api.Failure,
) -> String {
  json.object([
    #("generation", json.string(cursor.generation)),
    #("cursor", json.int(cursor.sequence)),
    #(
      "events",
      json.array(
        [
          json.object([
            #("type", json.string("failure")),
            #("data", sdk_http_api.reason(failure.code, failure.detail)),
          ]),
        ],
        fn(value) { value },
      ),
    ),
  ])
  |> json.to_string
}

fn stream_failure(
  writer: http_stream.Writer,
  cursor: session.Cursor,
  failure: sdk_http_api.Failure,
) -> mist.ChunkNext(a) {
  let _ = http_stream.send(writer, failure_batch(cursor, failure))
  http_stream.close(writer)
  mist.ChunkStop
}

fn session_stream_loop(
  state: State,
  message: StreamMessage,
  _connection: mist.Connection,
) -> mist.ChunkNext(State) {
  case state.initial {
    Some(batch) ->
      case http_stream.send(state.writer, batch) {
        Error(_) -> mist.ChunkStop
        Ok(_) -> {
          acknowledge(state.worker, "", state.cursor, message == StreamWake)
          process.send(state.subject, StreamWake)
          mist.ChunkContinue(State(..state, initial: None))
        }
      }
    None -> next_batch(state, message)
  }
}

fn next_batch(state: State, message: StreamMessage) -> mist.ChunkNext(State) {
  case
    read_batch(
      state.secret,
      state.ledger,
      state.worker,
      Some(state.cursor),
      state.tail,
    )
  {
    Error(failure) -> stream_failure(state.writer, state.cursor, failure)
    Ok(None) -> {
      http_stream.close(state.writer)
      mist.ChunkStop
    }
    Ok(Some(#(page, batch))) -> {
      let sent = case
        page.snapshot == None
        && list.is_empty(page.events)
        && message == StreamTick
      {
        True -> http_stream.keepalive(state.writer)
        False -> http_stream.send(state.writer, batch)
      }
      case sent {
        Error(_) -> mist.ChunkStop
        Ok(_) -> {
          acknowledge(state.worker, "", page.cursor, message == StreamWake)
          case message {
            StreamTick -> {
              let _ = albedo_clock.send_after(state.subject, 5000, StreamTick)
              Nil
            }
            StreamWake -> Nil
          }
          mist.ChunkContinue(State(..state, cursor: page.cursor))
        }
      }
    }
  }
}

pub fn cursor(
  parameters: List(#(String, String)),
  watching: Bool,
) -> Result(Option(session.Cursor), sdk_http_api.Failure) {
  case
    watching,
    list.key_find(parameters, "after_generation"),
    list.key_find(parameters, "after_seq")
  {
    _, Error(_), Error(_) -> Ok(None)
    False, _, _ -> Error(sdk_http_api.invalid("replay parameters require SSE"))
    True, Ok(generation), Ok(_) -> {
      use sequence <- result.try(sdk_http_api.integer_parameter(
        parameters,
        "after_seq",
        0,
        9_007_199_254_740_991,
      ))
      use _ <- result.try(
        case
          string.byte_size(generation) == 22
          && list.all(string.to_graphemes(generation), fn(character) {
            string.contains(
              "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
              character,
            )
          })
        {
          True -> Ok(Nil)
          False -> Error(sdk_http_api.invalid("invalid replay generation"))
        },
      )
      Ok(Some(session.Cursor(generation, sequence)))
    }
    True, Error(_), Ok(_) -> {
      use _ <- result.try(sdk_http_api.integer_parameter(
        parameters,
        "after_seq",
        0,
        9_007_199_254_740_991,
      ))
      Ok(None)
    }
    _, _, _ ->
      Error(sdk_http_api.invalid("after_generation requires after_seq"))
  }
}
