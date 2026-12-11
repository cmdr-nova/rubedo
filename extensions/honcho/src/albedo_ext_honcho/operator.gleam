//// The session's Honcho controls and their declarative slash-command page.

import albedo_clock
import albedo_ext_honcho/config
import albedo_ext_honcho/forks
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_ext_honcho/worker
import albedo_sdk/client_api as client
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/service
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/dynamic/decode
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/uri

const path = "/extensions/honcho/sessions/{session_id}"

const actions = ["bind", "backfill", "clone", "cancel-clone", "retry", "resend"]

pub fn commands() -> extension.Plugin {
  extension.CommandPlugin([
    command.resource(
      "/honcho",
      "Inspect or change this session's Honcho enrollment and delivery.",
    ),
  ])
}

/// The session resource the operator page reads, as clients key it.
fn session_url(session: String) -> String {
  "/extensions/honcho/sessions/" <> uri.percent_encode(session)
}

fn operation(method: http.Method, binding: client.Binding) -> client.Operation {
  let name = case method {
    http.Get -> "readHonchoSession"
    _ -> "changeHonchoSession"
  }
  client.Operation(..client.operation_defaults(name, method, path, 200), path: [
    #("session_id", binding),
  ])
}

pub fn clients() -> extension.Plugin {
  let session = client.Session("/id")
  extension.ClientPlugin([
    client.Command("/honcho", client.Read, [], operation(http.Get, session)),
    client.Command(
      "/honcho",
      client.Mutation,
      [client.choice_field("action", True, actions)],
      client.Operation(..operation(http.Post, session), body: [
        #("/action", client.Form("/action")),
      ]),
    ),
  ])
}

pub fn service(
  manager: worker.Manager,
  attachment: ledger.Lookup,
) -> extension.Started {
  extension.StartedService(
    service.json(4096, fn(daemon, parts, req) {
      use _ <- result.try(api.parameters(req, []))
      use session <- result.try(case parts {
        ["sessions", id] -> Ok(id)
        _ -> Error(api.Failure(404, "not_found", "Unknown Honcho resource"))
      })
      use found <- result.try(
        sessions.find(daemon.storage, session)
        |> result.map_error(api.Failure(503, "storage_unavailable", _)),
      )
      use <- bool.guard(
        found == None,
        Error(api.Failure(404, "not_found", "Unknown session")),
      )
      let access = ledger.Access(daemon.storage, attachment)
      case req.method {
        http.Get -> {
          use _ <- result.try(api.empty_body(req))
          status(access, session)
          |> result.map(api.reply(200, _))
          |> result.map_error(api.Failure(503, "storage_unavailable", _))
        }
        http.Post -> {
          use action <- result.try(api.body(
            req,
            ["action"],
            decode.field("action", decode.string, decode.success),
          ))
          use <- bool.guard(
            !list.contains(actions, action),
            Error(api.Failure(400, "invalid_action", "Unknown Honcho action")),
          )
          use _ <- result.try(
            change(manager, access, session, action)
            |> result.map_error(api.Failure(409, "honcho_conflict", _)),
          )
          daemon.invalidate([session_url(session)], [session], False)
          status(access, session)
          |> result.map(api.reply(200, _))
          |> result.map_error(api.Failure(503, "storage_unavailable", _))
        }
        _ ->
          Ok(api.method_not_allowed([http.Get, http.Post], "Use GET or POST"))
      }
    }),
  )
}

fn change(
  manager: worker.Manager,
  access: ledger.Access,
  session: String,
  action: String,
) -> Result(Nil, String) {
  use _ <- result.try(case action {
    "bind" -> {
      use o <- result.try(ledger.opening(access, session))
      ledger.bind(access, session, o, True)
    }
    "clone" | "cancel-clone" | "backfill" | "retry" | "resend" ->
      apply_session_action(access, session, action)
    _ ->
      Error(
        "Expected status, bind, clone, cancel-clone, backfill, retry, or resend",
      )
  })
  worker.send(manager, worker.Wake(session))
  Ok(Nil)
}

fn apply_session_action(
  access: ledger.Access,
  session: String,
  action: String,
) -> Result(Nil, String) {
  use dest <- result.try(config.owner_config())
  use conn, enabled <- ledger.with_default(access)
  use <- storage.transaction(conn)
  use row <- result.try(ledger.current_in(access, enabled, conn, session, dest))
  case action {
    "cancel-clone" -> forks.cancel(conn, session)
    "clone" ->
      forks.request(conn, row, ledger.current_in(access, enabled, conn, _, dest))
    "backfill" -> sql.backfill(conn, session)
    "retry" -> sql.unblock(conn, session)
    _ -> {
      use <- bool.guard(when: row.blocked == "", return: Ok(Nil))
      use pending <- result.try(
        sql.pending(conn, session) |> albedo_sqlite.optional_first,
      )
      use _ <- result.try(case pending {
        Some(entry) -> sql.attempt(conn, 0, session, entry.source_key)
        None -> Ok(Nil)
      })
      sql.unblock(conn, session)
    }
  }
}

type Snapshot {
  Snapshot(
    details: json.Json,
    enrolled: Bool,
    pending: Int,
    paused: option.Option(String),
    row: option.Option(sql.BindingRow),
    fork: option.Option(String),
  )
}

/// The session's enrollment and delivery state as data, for callers such as
/// the kernel binding that cannot show the operator page.
pub fn details(
  access: ledger.Access,
  session: String,
) -> Result(json.Json, String) {
  use snap <- result.map(snapshot(access, session))
  snap.details
}

fn snapshot(
  access: ledger.Access,
  session: String,
) -> Result(Snapshot, String) {
  use inspection <- result.try(ledger.inspection(access, session))
  use conn <- storage.reading(access.storage)
  use fork <- result.try(
    sql.fork_status(conn, session) |> albedo_sqlite.optional_first,
  )
  use pending <- result.try(
    sql.count_pending(conn, session) |> albedo_sqlite.first("No pending count"),
  )
  use row <- result.try(
    sql.binding(conn, session) |> albedo_sqlite.optional_first,
  )
  let #(enrolled, paused) = case inspection {
    ledger.Active(binding) ->
      case binding.blocked {
        "" -> #(True, None)
        reason -> #(True, Some(reason))
      }
    ledger.Inactive(reason) -> #(False, Some(reason))
  }
  let details =
    json.object([
      #("enrolled", json.bool(enrolled)),
      #("pending", json.int(pending)),
      #("fork_copy", json.nullable(fork, json.string)),
      #(
        "endpoint",
        json.nullable(option.map(row, fn(b) { b.endpoint }), json.string),
      ),
      #(
        "human_peer",
        json.nullable(option.map(row, fn(b) { b.human }), json.string),
      ),
      #(
        "assistant_peer",
        json.nullable(option.map(row, fn(b) { b.assistant }), json.string),
      ),
      #(
        "next_attempt_ms",
        json.nullable(
          option.then(row, fn(b) { timestamp(b.next_attempt) }),
          json.int,
        ),
      ),
      #(
        "workspace",
        json.nullable(option.map(row, fn(b) { b.workspace }), json.string),
      ),
      #(
        "remote_session",
        json.nullable(option.map(row, fn(b) { b.remote }), json.string),
      ),
      #(
        "last_delivery_ms",
        json.nullable(
          option.then(row, fn(b) { timestamp(b.last_delivery) }),
          json.int,
        ),
      ),
      #("paused", json.nullable(paused, json.string)),
    ])
  Ok(Snapshot(details, enrolled, pending, paused, row, fork))
}

fn timestamp(ms: Int) -> option.Option(Int) {
  case ms {
    0 -> None
    t -> Some(t)
  }
}

fn status(access: ledger.Access, session: String) -> Result(json.Json, String) {
  use snap <- result.try(snapshot(access, session))
  let details = snap.details
  let enrolled = snap.enrolled
  let pending = snap.pending
  let paused = snap.paused
  let row = snap.row
  let fork = snap.fork
  let binding = client.Literal(json.string(session))
  use controls <- result.map(
    client.actions(
      list.map(actions, fn(action) {
        let confirmation = case action {
          "resend" ->
            Some(
              "Resend the pending message? Honcho may already have received it.",
            )
          "backfill" ->
            Some("Send earlier eligible messages in this session to Honcho?")
          "clone" ->
            Some(
              "Copy the enrolled parent conversation through this fork point?",
            )
          _ -> None
        }
        client.Action(
          action,
          action,
          "",
          confirmation,
          [],
          client.Operation(..operation(http.Post, binding), body: [
            #("/action", client.Literal(json.string(action))),
          ]),
        )
      }),
    ),
  )
  let summary =
    case enrolled {
      True -> "Enrolled"
      False -> "Not enrolled"
    }
    <> " · "
    <> int.to_string(pending)
    <> " pending"
  let rows = case row {
    None -> []
    Some(b) ->
      [
        Some(client.PageRow(
          "destination",
          "Workspace: " <> b.workspace,
          None,
          "plain",
          Some("Endpoint: " <> b.endpoint),
          json.null(),
        )),
        Some(status_row("remote", "Remote session", b.remote)),
        Some(status_row("peers", "Peers", b.human <> " / " <> b.assistant)),
        option.map(fork, status_row("fork", "Fork copy", _)),
        timestamp_row("delivered", "Last delivery", b.last_delivery),
        timestamp_row("retry", "Next attempt", b.next_attempt),
      ]
      |> list.filter_map(option.to_result(_, Nil))
  }
  let rows = case paused {
    None -> rows
    Some(reason) -> [
      client.PageRow(
        "paused",
        "Delivery paused",
        None,
        "warning",
        Some(reason),
        json.null(),
      ),
      ..rows
    ]
  }
  json.object([
    #("status", details),
    #(
      "page",
      client.page(client.Page(
        "Honcho",
        summary,
        "No destination bound",
        None,
        controls,
        rows,
      )),
    ),
  ])
}

fn status_row(id: String, title: String, value: String) -> client.PageRow {
  client.PageRow(id, title <> ": " <> value, None, "plain", None, json.null())
}

fn timestamp_row(
  id: String,
  title: String,
  value: Int,
) -> option.Option(client.PageRow) {
  case value {
    0 -> None
    _ -> Some(status_row(id, title, albedo_clock.format_rfc3339(value)))
  }
}
