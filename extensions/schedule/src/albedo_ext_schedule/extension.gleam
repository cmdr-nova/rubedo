import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_ext_schedule/generated/sql/migrations/revision_sql
import albedo_ext_schedule/ledger
import albedo_sdk/client_api
import albedo_sdk/command.{Argument, Command, Data}
import albedo_sdk/extension
import albedo_sdk/migration
import albedo_sdk/page
import albedo_sdk/service as http_service
import albedo_sdk/storage
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

import albedo_ext_schedule/service
import albedo_ext_schedule/transfer
import albedo_sdk/capability

pub fn extension() -> extension.Extension {
  extension.Extension(
    "schedule",
    "Durable session prompts, recurring reminders, and idle heartbeats.",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.ClientPlugin([
        client_api.Command(
          "/schedule",
          client_api.Read,
          [],
          client_api.Operation(
            ..client_api.operation_defaults(
              "listSchedule",
              http.Get,
              "/extensions/schedule/jobs",
              200,
            ),
            query: [#("session_id", client_api.Session("/id"))],
          ),
        ),
      ]),
      extension.GlancePlugin(service.sidebar, service.resource_url),
      // Defaulted columns: a build without them reads the rows it knows.
      extension.MigrationPlugin(extension.column_migration(
        "schedule_revision",
        migration.Additive,
        revision_sql.add_schedule_columns,
      )),
      extension.ServicePlugin(http_service.json(65_536, service.dispatch)),
      extension.CleanPlugin(ledger_sql.delete_session),
      extension.SchedulePlugin(due),
      extension.ManagedPlugin(fn(_) {
        Ok(extension.Managed(..extension.empty(), commands: [command()]))
      }),
    ],
    extension.schema_initialise(ledger_sql.initialise_schema),
    tables:,
    uses:,
  )
}

/// The table this extension keeps its jobs in.
pub const tables = ["schedules"]

/// The registry's dispatcher delivers each due occurrence and advances it
/// through the job it came from.
fn due(db: storage.Storage, time: Int) -> Result(List(extension.Due), String) {
  use jobs <- result.map(ledger.due(db, time))
  list.map(jobs, fn(job) {
    extension.Due(
      job.id,
      job.session,
      job.kind,
      job.prompt,
      job.next_at,
      fn(connection, now) { ledger.advance_in(connection, job, now) },
    )
  })
}

/// The command reads its handle and session from the context the host runs
/// it with, so the composition's copies of it carry no handle.
pub fn command() -> command.Command(command.Invocation) {
  Command(
    "/schedule",
    "List or manage scheduled prompts in this session: add <in:seconds|every:seconds> <prompt>, heartbeat <every:seconds> <prompt>, edit <id> <in:seconds|every:seconds> <prompt>, delete <id>. Intervals are 60–31536000 seconds. Heartbeats skip busy sessions. Once and recurring prompts steer ordinary running turns at their next step; exclusive turns finish first. Scheduled turns keep their final text in this session's transcript and do not deliver it to external channels (such as iMessage or Discord); prompts that should notify externally must call the channel's send API explicitly.",
    [
      Argument("action", "list, add, heartbeat, edit, delete", False, []),
      Argument("details", "schedule or id and prompt", False, []),
    ],
    True,
    False,
    False,
    None,
    fn(context: command.Invocation, _, args) {
      let db = context.storage
      let session = context.session
      let #(action, details) = page.args(args, "list")
      use value <- result.try(case action {
        "list" ->
          ledger.list(db, session, 200)
          |> result.map(fn(jobs) { json.array(jobs, ledger.to_json) })
        "delete" -> {
          use id <- result.try(parse_id(details))
          ledger.delete(db, session, id)
          |> result.map(fn(deleted) {
            json.object([#("deleted", json.bool(deleted))])
          })
        }
        "add" | "heartbeat" -> {
          use #(kind, delay, every, prompt) <- result.try(parse(
            details,
            action == "heartbeat",
          ))
          ledger.save(db, session, None, kind, prompt, delay, every)
          |> result.map_error(ledger.error_text)
          |> result.map(ledger.to_json)
        }
        "edit" -> {
          let #(id_text, rest) = page.split(details)
          use id <- result.try(parse_id(id_text))
          use current <- result.try(
            ledger.get(db, session, id) |> result.map_error(ledger.error_text),
          )
          use #(kind, delay, every, prompt) <- result.try(parse(
            rest,
            current.kind == "heartbeat",
          ))
          ledger.save(db, session, Some(id), kind, prompt, delay, every)
          |> result.map_error(ledger.error_text)
          |> result.map(ledger.to_json)
        }
        _ -> Error("use list, add, heartbeat, edit, or delete")
      })
      Ok(Data(value))
    },
  )
}

fn parse_id(text: String) -> Result(Int, String) {
  int.parse(string.trim(text))
  |> result.replace_error("expected a schedule id")
}

fn parse(
  text: String,
  heartbeat: Bool,
) -> Result(#(String, Int, Option(Int), String), String) {
  let #(timing, prompt) = page.split(text)
  use #(mode, seconds_text) <- result.try(
    string.split_once(timing, ":")
    |> result.replace_error("expected in:seconds or every:seconds"),
  )
  use seconds <- result.try(
    int.parse(seconds_text)
    |> result.replace_error("seconds must be an integer"),
  )
  case seconds < 60 || seconds > 31_536_000 || string.trim(prompt) == "" {
    True -> Error("interval must be 60–31536000 seconds and prompt nonempty")
    False ->
      case mode, heartbeat {
        "in", False -> Ok(#("once", seconds, None, prompt))
        "every", True -> Ok(#("heartbeat", seconds, Some(seconds), prompt))
        "every", False -> Ok(#("recurring", seconds, Some(seconds), prompt))
        _, _ ->
          Error(
            "use in:seconds or every:seconds; heartbeat requires every:seconds",
          )
      }
  }
}

/// The host capabilities this extension uses: it announces schedule changes,
/// and its service reads the session a new schedule names to check that it
/// exists.
pub const uses = [capability.History, capability.Invalidate]
