//// Session-owned job observations, explicit process-group stops, and what
//// jobs printed: the kernel's job book (finished jobs too) and pages of one
//// job's output.

import albedo_clock
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/input
import albedo_sdk/kernel
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

pub fn operation() -> client_api.Operation {
  client_api.Operation(
    ..client_api.operation_defaults(
      "listJobs",
      Get,
      "/extensions/run/sessions/{session_id}/jobs",
      200,
    ),
    path: [#("session_id", client_api.Session("/id"))],
  )
}

fn failure(error: command.StateError) -> api.Failure {
  case error {
    command.SessionUnavailable ->
      api.Failure(404, "session_not_found", "session was not found")
    command.JobNotFound -> api.Failure(404, "job_not_found", "job not found")
    command.OutputLost(detail) ->
      api.Failure(
        409,
        "output_lost",
        command.state_error_text(command.OutputLost(detail)),
      )
    command.Other(detail) -> api.Failure(503, "job_operation_failed", detail)
  }
}

/// The most output one page carries, the kernel's own preview bound.
const page_limit = 65_536

/// The longest quiet-cell code preview placed in a job page row's detail.
const code_preview_limit = 400

const code_preview_lines = 6

fn refusal(failure: kernel.JobFailure) -> command.StateError {
  case failure {
    kernel.NoSuchJob -> command.JobNotFound
    kernel.OutputLost(why) -> command.OutputLost(why)
    kernel.Rejected(why) | kernel.Unavailable(why) -> command.Other(why)
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let book = daemon.kernel_jobs
  use parameters <- result.try(
    api.parameters(req, case job_route(path) {
      Ok(#(_, _, "output")) -> ["offset", "limit"]
      _ -> []
    }),
  )
  case req.method, path, job_route(path) {
    Get, ["sessions", id, "jobs"], _ -> {
      use declared_actions <- result.try(
        actions(id)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      let now_ms = albedo_clock.system_ms()
      use jobs_json <- result.try(
        daemon.session_state(id).state(
          command.KernelJobs(fn(jobs, live_job_count) {
            json.object(kernel.jobs_fields(jobs, live_job_count))
          }),
        )
        |> result.map_error(failure),
      )
      use #(jobs, live_job_count) <- result.try(
        json.parse(json.to_string(jobs_json), jobs_decoder())
        |> result.replace_error(api.Failure(
          500,
          "invalid_job_observation",
          "unexpected job observation shape",
        )),
      )
      let cell_ids =
        list.filter_map(jobs, fn(job) {
          case job.kind {
            "cell" -> Ok(job.id)
            _ -> Error(Nil)
          }
        })
      let quiet_cells = case cell_ids {
        [] -> dict.new()
        _ ->
          case
            daemon.session_state(id).state(
              command.KernelRead(fn(attached) {
                Ok(
                  quiet_cell_sources(book, id, attached, cell_ids)
                  |> dict.to_list
                  |> list.map(fn(entry) {
                    #(entry.0, json.nullable(entry.1, json.string))
                  })
                  |> json.object,
                )
              }),
            )
          {
            Ok(encoded) ->
              json.parse(
                json.to_string(encoded),
                decode.dict(decode.string, decode.optional(decode.string)),
              )
              |> result.unwrap(dict.new())
            Error(_) -> dict.new()
          }
      }
      let observed =
        json.object([
          #(
            "page",
            descriptor(
              declared_actions,
              jobs,
              live_job_count,
              quiet_cells,
              now_ms,
            ),
          ),
          ..kernel.jobs_fields(jobs, live_job_count)
        ])
      Ok(api.reply(200, observed))
    }
    Post, _, Ok(#(id, job, "stop")) -> {
      use _ <- result.try(api.empty_body(req))
      use _ <- result.try(
        daemon.session_state(id).state(command.KernelStopJob(job))
        |> result.map_error(failure),
      )
      let _ =
        daemon.inbox.post(
          daemon.storage,
          input.note(
            id,
            "jobs",
            "stopped background job " <> job,
            "<system-note>background job "
              <> job
              <> " was stopped</system-note>",
          ),
        )
      Ok(api.reply(200, json.object([#("stopped", json.string(job))])))
    }
    Get, ["sessions", id, "jobs", "recent"], _ -> {
      use jobs <- result.try(
        daemon.session_state(id).state(
          command.KernelRead(fn(attached) {
            book.list(id, attached)
            |> result.map(fn(jobs) { json.array(jobs, kernel.record_json) })
            |> result.map_error(refusal)
          }),
        )
        |> result.map_error(failure),
      )
      Ok(api.reply(200, json.object([#("items", jobs)])))
    }
    Get, _, Ok(#(id, job, "output")) -> {
      use offset <- result.try(case list.key_find(parameters, "offset") {
        Ok(_) ->
          api.integer_parameter(parameters, "offset", 0, 9_007_199_254_740_991)
          |> result.map(Some)
        Error(_) -> Ok(None)
      })
      use limit <- result.try(api.integer_parameter(
        parameters,
        "limit",
        16_384,
        page_limit,
      ))
      use _ <- result.try(case limit >= 4 {
        True -> Ok(Nil)
        False -> Error(api.invalid("a page holds at least four bytes"))
      })
      use page <- result.try(
        daemon.session_state(id).state(
          command.KernelRead(fn(attached) {
            book.read(id, attached, job, offset, limit)
            |> result.map(kernel.page_json)
            |> result.map_error(refusal)
          }),
        )
        |> result.map_error(failure),
      )
      Ok(api.reply(200, page))
    }
    _, ["sessions", _, "jobs"], _
    | _, ["sessions", _, "jobs", "recent"], _
    | _, _, Ok(_)
    -> Error(api.Failure(405, "method_not_allowed", "unsupported job method"))
    _, _, _ -> Error(api.Failure(404, "not_found", "job resource not found"))
  }
}

fn job_decoder() -> decode.Decoder(kernel.Job) {
  use id <- decode.field("id", decode.string)
  use pid <- decode.field("pid", decode.optional(decode.int))
  use command <- decode.field("command", decode.string)
  use kind <- decode.field("kind", decode.string)
  use parent_id <- decode.field("parent_id", decode.optional(decode.string))
  use started_at <- decode.field("started_at", decode.int)
  decode.success(kernel.Job(
    id:,
    pid:,
    command:,
    service: False,
    kind:,
    parent_id:,
    started_at:,
  ))
}

fn jobs_decoder() -> decode.Decoder(#(List(kernel.Job), Option(Int))) {
  use items <- decode.field("items", decode.list(job_decoder()))
  use live_job_count <- decode.field(
    "live_job_count",
    decode.optional(decode.int),
  )
  decode.success(#(items, live_job_count))
}

fn quiet_cell_sources(
  book: kernel.Jobs,
  id: String,
  attached: Option(kernel.Kernel),
  cell_ids: List(String),
) -> Dict(String, Option(String)) {
  case attached {
    None -> dict.new()
    Some(_) ->
      list.filter_map(cell_ids, fn(cell_id) {
        case book.read(id, attached, cell_id, None, 4) {
          Ok(page) if page.job.bytes == 0 -> Ok(#(cell_id, page.source))
          _ -> Error(Nil)
        }
      })
      |> dict.from_list
  }
}

/// Minute-granularity elapsed label for a running job (`<1 min`, `26 min`,
/// `1 h 12 min`), or `""` when its start time is unknown.
pub fn format_running(started_at: Int, now_ms: Int) -> String {
  case started_at > 0 {
    False -> ""
    True -> {
      let elapsed_ms = int.max(0, now_ms - started_at)
      let minutes = elapsed_ms / 60_000
      case minutes < 1 {
        True -> "<1 min"
        False ->
          case minutes < 60 {
            True -> int.to_string(minutes) <> " min"
            False -> {
              let hours = minutes / 60
              let rest = minutes % 60
              case rest {
                0 -> int.to_string(hours) <> " h"
                _ ->
                  int.to_string(hours) <> " h " <> int.to_string(rest) <> " min"
              }
            }
          }
      }
    }
  }
}

/// A short bounded preview of a quiet cell's source (up to 6 lines and 400
/// scalars) for the `/jobs` page row detail.
pub fn code_preview(source: String) -> String {
  let lines = string.split(source, "\n")
  let kept = list.take(lines, code_preview_lines)
  let snippet = string.join(kept, "\n") |> string.trim_end
  let truncated = case list.length(lines) > code_preview_lines {
    True -> snippet <> "\n…"
    False -> snippet
  }
  api.scalar_prefix(truncated, code_preview_limit)
}

pub fn descriptor(
  declared_actions: client_api.Actions,
  jobs: List(kernel.Job),
  live_job_count: Option(Int),
  quiet_cells: Dict(String, Option(String)),
  now_ms: Int,
) -> json.Json {
  let count =
    option.lazy_unwrap(live_job_count, fn() {
      list.count(jobs, fn(job) { job.parent_id == None })
    })
  let ordered = order_jobs(jobs)
  client_api.page(client_api.Page(
    title: "jobs",
    summary: case count {
      1 -> "1 background job running"
      count -> int.to_string(count) <> " background jobs running"
    },
    empty_state: "no background jobs running",
    glance: None,
    actions: declared_actions,
    rows: list.map(ordered, fn(job) {
      let title = case job.command {
        "" -> "job " <> job.id
        cmd -> cmd
      }
      let pid = case job.pid {
        Some(p) -> " · pid " <> int.to_string(p)
        None -> ""
      }
      let prefix = case job.parent_id {
        Some(_) -> "  └ "
        None -> ""
      }
      let elapsed = format_running(job.started_at, now_ms)
      let elapsed_tag = case elapsed {
        "" -> ""
        s -> " · " <> s
      }
      client_api.PageRow(
        id: job.id,
        text: api.scalar_prefix(prefix <> title <> pid <> elapsed_tag, 4096),
        badge: None,
        tone: "active",
        detail: Some(row_detail(job, pid, elapsed, ordered, quiet_cells, now_ms)),
        resource: json.null(),
      )
    }),
  ))
}

fn row_detail(
  job: kernel.Job,
  pid: String,
  elapsed: String,
  all_jobs: List(kernel.Job),
  quiet_cells: Dict(String, Option(String)),
  now_ms: Int,
) -> String {
  let running = case elapsed {
    "" -> "running"
    s -> "running " <> s
  }
  let head = running <> " · " <> job.kind <> pid
  let children = case job.kind {
    "cell" -> {
      let kids = list.filter(all_jobs, fn(c) { c.parent_id == Some(job.id) })
      case kids {
        [] -> ""
        _ -> {
          let lines =
            list.take(kids, 3)
            |> list.map(fn(child) {
              let child_title = case child.command {
                "" -> "job " <> child.id
                cmd -> cmd
              }
              let child_elapsed = case
                format_running(child.started_at, now_ms)
              {
                "" -> "running"
                s -> "running " <> s
              }
              "↳ " <> child_title <> " · " <> child_elapsed
            })
          let extra = case list.length(kids) > 3 {
            True -> ["… +" <> int.to_string(list.length(kids) - 3) <> " more"]
            False -> []
          }
          "\n" <> string.join(list.append(lines, extra), "\n")
        }
      }
    }
    _ -> ""
  }
  let quiet = case dict.get(quiet_cells, job.id) {
    Ok(maybe_source) -> {
      let waiting = "\n\n(・ω・)ﾉ waiting for output…"
      case maybe_source {
        Some(source) ->
          case string.trim(source) {
            "" -> waiting
            _ -> waiting <> "\n\n```python\n" <> code_preview(source) <> "\n```"
          }
        None -> waiting
      }
    }
    Error(_) -> ""
  }
  head <> children <> quiet
}

fn order_jobs(jobs: List(kernel.Job)) -> List(kernel.Job) {
  let ids = list.map(jobs, fn(j) { j.id })
  let roots =
    list.filter(jobs, fn(j) {
      !list.contains(ids, option.unwrap(j.parent_id, ""))
    })
  list.flat_map(roots, fn(r) {
    [r, ..list.filter(jobs, fn(j) { j.parent_id == Some(r.id) })]
  })
}

fn actions(id: String) -> Result(client_api.Actions, String) {
  client_api.actions([
    client_api.Action(
      id: "stop",
      label: "stop",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Stop this background job?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation_defaults(
          "stopJob",
          Post,
          "/extensions/run/sessions/{session_id}/jobs/{job_id}/stop",
          200,
        ),
        path: [
          #("session_id", client_api.Literal(json.string(id))),
          #("job_id", client_api.Row("/id")),
        ],
      ),
    ),
  ])
}

fn job_route(path: List(String)) -> Result(#(String, String, String), Nil) {
  case path {
    ["sessions", id, "jobs", ..rest] ->
      case list.reverse(rest) {
        [a, ..s] if { a == "stop" || a == "output" } && s != [] ->
          Ok(#(
            id,
            list.reverse(s)
              |> list.map(fn(x) { uri.percent_decode(x) |> result.unwrap(x) })
              |> string.join("/"),
            a,
          ))
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}
