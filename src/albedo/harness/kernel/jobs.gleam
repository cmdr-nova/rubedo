//// The kernel's own book of jobs: every job its run plugin still knows, the
//// finished ones too, and pages of what they printed. The daemon asks the
//// kernel each time and keeps nothing, so the book is as long-lived as the
//// kernel's retained output; a released kernel's book is read from the file
//// it saved beside its state.

import albedo/harness/kernel.{type Kernel}
import albedo/harness/kernel/driver
import albedo/harness/kernel/job_window
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type JobState {
  Running
  Exited
}

pub fn state_name(state: JobState) -> String {
  case state {
    Running -> "running"
    Exited -> "exited"
  }
}

fn parse_state(name: String) -> Result(JobState, Nil) {
  case name {
    "running" -> Ok(Running)
    "exited" -> Ok(Exited)
    _ -> Error(Nil)
  }
}

/// One job. `state` is `running` or `exited`; times are wall-clock
/// milliseconds, and `bytes` is everything the job has written.
pub type Record {
  Record(
    id: String,
    command: String,
    state: JobState,
    exit_code: Option(Int),
    timed_out: Bool,
    service: Bool,
    kind: String,
    parent_id: Option(String),
    started_at: Int,
    ended_at: Option(Int),
    bytes: Int,
  )
}

/// A page of a job's output: the bytes it spans and the text they hold.
pub type Page {
  Page(job: Record, offset: Int, next_offset: Int, text: String)
}

pub type Failure {
  NoSuchJob
  /// The page is beyond what the kernel kept of the output.
  OutputLost(String)
  Rejected(String)
  Unavailable(String)
}

fn ask_list(kernel: Kernel) -> Result(String, String) {
  driver.job_list(kernel)
}

fn ask_read(
  kernel: Kernel,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(String, String) {
  driver.job_read(kernel, id, offset, limit)
}

/// A kernel on another python bundle or protocol ends its link on a frame it
/// does not know, so it is never asked: it has no job book to show.
fn knows_the_book(attached: Kernel) -> Bool {
  case kernel.stale(attached) {
    Some(kernel.Bundle) | Some(kernel.Protocol) -> False
    _ -> True
  }
}

/// Every job the kernel knows, newest first; none for a kernel that does not
/// know the job book yet.
pub fn list(kernel: Kernel) -> Result(List(Record), Failure) {
  use <- bool.guard(!knows_the_book(kernel), Ok([]))
  use reply <- result.try(ask_list(kernel) |> result.map_error(Unavailable))
  decode_reply(reply, {
    use jobs <- decode.field("jobs", decode.list(record()))
    decode.success(jobs)
  })
}

/// One page of a job's output, at most `limit` bytes from `offset`, or the
/// page that ends the output when there is no offset.
pub fn read(
  kernel: Kernel,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(Page, Failure) {
  use <- bool.guard(
    !knows_the_book(kernel),
    Error(Unavailable(
      "this kernel predates the job book; it is replaced when its session is idle",
    )),
  )
  use reply <- result.try(
    ask_read(kernel, id, offset, limit) |> result.map_error(Unavailable),
  )
  decode_reply(reply, {
    use job <- decode.field("job", record())
    use offset <- decode.field("offset", decode.int)
    use next_offset <- decode.field("next_offset", decode.int)
    use text <- decode.field("text", decode.string)
    decode.success(Page(job, offset, next_offset, text))
  })
}

/// A reply's fields when it says `ok`, else the failure it names.
fn decode_reply(
  reply: String,
  fields: decode.Decoder(a),
) -> Result(a, Failure) {
  let outcome = {
    use ok <- decode.field("ok", decode.bool)
    case ok {
      True -> decode.then(fields, fn(value) { decode.success(Ok(value)) })
      False -> {
        use code <- decode.optional_field("code", "failed", decode.string)
        use error <- decode.optional_field("error", "", decode.string)
        decode.success(Error(refusal(code, error)))
      }
    }
  }
  json.parse(reply, outcome)
  |> result.replace_error(Unavailable("the kernel answered unexpectedly"))
  |> result.flatten
}

fn refusal(code: String, error: String) -> Failure {
  case code {
    "not_found" -> NoSuchJob
    "lost" -> OutputLost(error)
    "invalid" -> Rejected(error)
    _ -> Unavailable(error)
  }
}

/// The finished jobs a released kernel saved beside the session's state,
/// newest first: what the routes show while no kernel is attached, so a
/// viewer never boots one.
pub fn saved_list(
  home: String,
  session: String,
) -> Result(List(Record), Failure) {
  use saved <- result.map(saved(home, session))
  list.map(saved, fn(job) { job.record })
}

/// A page of a saved job's output, cut exactly as the kernel's read_window
/// cuts a finished job's.
pub fn saved_read(
  home: String,
  session: String,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(Page, Failure) {
  use saved <- result.try(saved(home, session))
  use job <- result.try(
    list.find(saved, fn(job) { job.record.id == id })
    |> result.replace_error(NoSuchJob),
  )
  case
    job_window.read(
      job.spill,
      job.spilled,
      job.record.bytes,
      job.tail,
      offset,
      limit,
    )
  {
    Ok(#(start, end, text)) -> Ok(Page(job.record, start, end, text))
    Error(_) -> Error(OutputLost("requested output was not retained"))
  }
}

type Saved {
  Saved(
    record: Record,
    spill: Option(String),
    spilled: Int,
    tail: Option(BitArray),
  )
}

fn saved(home: String, session: String) -> Result(List(Saved), Failure) {
  // session_namespace.state_path's rule: an id that is no file name has none.
  use <- bool.guard(
    session == ""
      || string.contains(session, "/")
      || string.contains(session, ".."),
    Ok([]),
  )
  let state_path = home <> "/kernels/" <> session <> ".state"
  let job = {
    use record <- decode.then(record())
    use spill <- decode.field("spill", decode.optional(decode.string))
    use spilled <- decode.field("spilled", decode.int)
    use tail <- decode.field("tail", decode.optional(decode.string))
    decode.success(Saved(
      record,
      spill,
      spilled,
      option.then(tail, fn(text) {
        bit_array.base64_decode(text) |> option.from_result
      }),
    ))
  }
  json.parse(
    job_window.listing(state_path),
    decode.at(["jobs"], decode.list(job)),
  )
  |> result.replace_error(Unavailable("the saved job book is unreadable"))
}

fn record() -> decode.Decoder(Record) {
  use id <- decode.field("id", decode.string)
  use command <- decode.field("command", decode.string)
  use state_name <- decode.field("state", decode.string)
  let state = parse_state(state_name) |> result.unwrap(Running)
  use exit_code <- decode.field("exit_code", decode.optional(decode.int))
  use timed_out <- decode.field("timed_out", decode.bool)
  use service <- decode.field("service", decode.bool)
  use kind <- decode.optional_field("kind", "command", decode.string)
  use parent_id <- decode.optional_field(
    "parent_id",
    None,
    decode.optional(decode.string),
  )
  use started_at <- decode.field("started_at", decode.int)
  use ended_at <- decode.field("ended_at", decode.optional(decode.int))
  use bytes <- decode.field("bytes", decode.int)
  decode.success(Record(
    id,
    command,
    state,
    exit_code,
    timed_out,
    service,
    kind,
    parent_id,
    started_at,
    ended_at,
    bytes,
  ))
}

pub fn record_json(job: Record) -> json.Json {
  json.object([
    #("id", json.string(job.id)),
    #("command", json.string(job.command)),
    #("state", json.string(state_name(job.state))),
    #("exit_code", json.nullable(job.exit_code, json.int)),
    #("timed_out", json.bool(job.timed_out)),
    #("service", json.bool(job.service)),
    #("kind", json.string(job.kind)),
    #("parent_id", json.nullable(job.parent_id, json.string)),
    #("started_at", json.int(job.started_at)),
    #("ended_at", json.nullable(job.ended_at, json.int)),
    #("bytes", json.int(job.bytes)),
  ])
}

pub fn page_json(page: Page) -> json.Json {
  json.object([
    #("job", record_json(page.job)),
    #("offset", json.int(page.offset)),
    #("next_offset", json.int(page.next_offset)),
    #("text", json.string(page.text)),
  ])
}

/// A live job reported by the Python kernel.
pub type Job =
  kernel.Job

/// Wire fields shared by the command result and the jobs resource page.
pub fn jobs_fields(
  jobs: List(Job),
  live_job_count: Option(Int),
) -> List(#(String, json.Json)) {
  [
    #("items", json.array(jobs, kernel.job_json)),
    #("live_job_count", json.nullable(live_job_count, json.int)),
  ]
}

/// `live`, or the saved book once the kernel it asked stopped under it: a
/// release saves the book before it stops the kernel.
pub fn from_book(
  attached: kernel.Kernel,
  live: fn() -> Result(a, Failure),
  saved: fn() -> Result(a, Failure),
) -> Result(a, Failure) {
  case live() {
    Error(Unavailable(_)) as failed ->
      case kernel.alive(attached) {
        True -> failed
        False -> saved()
      }
    answered -> answered
  }
}
