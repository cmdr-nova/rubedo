//// Scheduled prompts of moved sessions, and the source's jobs a move
//// disarms.

import albedo/harness/extensions/schedule/ledger as schedule
import albedo/harness/sdk/http_api
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/transfer.{RowId, Shift, Table}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "schedule",
      [Table("schedules", 1, scope, ["sessions"])],
      [],
    ),
    shifts: [Shift("schedules", "id", RowId("schedules"))],
    bindings:,
    disarm: fn(db, binding) { disarm(storage.ledger(db), binding) },
    refuse: fn(db, arrival) { refuse(storage.ledger(db), arrival) },
    remap:,
  )
}

/// A job's source id becomes its id here, shifted like the imported rows.
fn remap(
  occurrence: transfer.Occurrence,
  offset: fn(transfer.Sequence) -> Int,
) -> transfer.Occurrence {
  case occurrence.kind == transfer.schedule, int.parse(occurrence.origin) {
    True, Ok(source) ->
      transfer.Occurrence(
        ..occurrence,
        origin: int.to_string(source + offset(RowId("schedules"))),
      )
    _, _ -> occurrence
  }
}

/// Every job of `sessions`, with its prompt and cadence.
fn bindings(
  context: transfer.BindingsContext,
) -> Result(List(transfer.Binding), String) {
  use jobs <- result.try(schedule.for_sessions(context.ledger, context.sessions))
  Ok(list.map(jobs, binding))
}

fn binding(job: schedule.Job) -> transfer.Binding {
  let kind = case job.kind {
    "heartbeat" -> transfer.heartbeat
    _ -> transfer.schedule
  }
  let id = int.to_string(job.id)
  let cadence = case job.every {
    Some(seconds) -> "every " <> duration(seconds)
    None -> "once, due " <> http_api.timestamp(job.next_at * 1000)
  }
  transfer.Binding(
    kind:,
    id:,
    session: job.session,
    label: kind <> " #" <> id,
    detail: job.prompt <> " · " <> cadence,
    old_url: None,
    new_url: None,
    locate: None,
  )
}

fn duration(seconds: Int) -> String {
  let unit = fn(size, name) {
    case seconds % size {
      0 -> Ok(int.to_string(seconds / size) <> name)
      _ -> Error(Nil)
    }
  }
  unit(86_400, "d")
  |> result.lazy_or(fn() { unit(3600, "h") })
  |> result.lazy_or(fn() { unit(60, "m") })
  |> result.unwrap(int.to_string(seconds) <> "s")
}

/// Deletes the job; one already gone is fine.
fn disarm(db: store.Store, binding: transfer.Binding) -> Result(Nil, String) {
  use id <- result.try(job_id(binding.id))
  schedule.delete(db, binding.session, id) |> result.replace(Nil)
}

/// A job of a moved session that came due is deleted; named the first time.
fn refuse(
  db: store.Store,
  arrival: transfer.Arrival,
) -> Result(option.Option(String), String) {
  case arrival.kind == transfer.schedule {
    False -> Ok(None)
    True -> {
      use id <- result.try(job_id(arrival.id))
      case schedule.get(db, arrival.session, id) {
        Error(_) -> Ok(None)
        Ok(job) -> {
          use deleted <- result.try(schedule.delete(db, job.session, id))
          case deleted {
            True -> Ok(Some("Scheduled " <> job.kind <> " #" <> arrival.id))
            False -> Ok(None)
          }
        }
      }
    }
  }
}

fn job_id(id: String) -> Result(Int, String) {
  int.parse(id) |> result.replace_error("not a schedule id: " <> id)
}
