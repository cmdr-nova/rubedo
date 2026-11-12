//// Session-owned job observations, explicit process-group stops, and what
//// jobs printed: the kernel's job book (finished jobs too) and pages of one
//// job's output.

import albedo/daemon/http_api as api
import albedo/harness/client_api
import albedo/harness/command
import albedo/harness/extension
import albedo/harness/extensions/python/job_book
import albedo/harness/extensions/python/kernel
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

fn failure(detail: String) -> api.Failure {
  case detail {
    "session unavailable" -> api.failure("session not found")
    "job not found" -> api.Failure(404, "job_not_found", detail)
    _ ->
      case string.starts_with(detail, output_lost) {
        True -> api.Failure(409, "output_lost", detail)
        False -> api.Failure(503, "job_operation_failed", detail)
      }
  }
}

/// How a read failure that is not a missing job begins, for `failure`.
const output_lost = "output no longer retained: "

/// The most output one page carries, the kernel's own preview bound.
const page_limit = 65_536

fn refusal(failure: job_book.Failure) -> String {
  case failure {
    job_book.NoSuchJob -> "job not found"
    job_book.OutputLost(why) -> output_lost <> why
    job_book.Rejected(why) | job_book.Unavailable(why) -> why
  }
}

/// `live`, or the saved book once the kernel it asked stopped under it: a
/// release saves the book before it stops the kernel.
fn from_book(
  attached: kernel.Kernel,
  live: fn() -> Result(a, job_book.Failure),
  saved: fn() -> Result(a, job_book.Failure),
) -> Result(a, job_book.Failure) {
  case live() {
    Error(job_book.Unavailable(_)) as failed ->
      case kernel.alive(attached) {
        True -> failed
        False -> saved()
      }
    answered -> answered
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let home = daemon.home
  use parameters <- result.try(
    api.parameters(req, case job_route(path) {
      Ok(#(_, _, "output")) -> ["offset", "limit"]
      _ -> []
    }),
  )
  case req.method, path {
    Get, ["sessions", id, "jobs"] -> {
      use declared_actions <- result.try(
        actions(id)
        |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
      )
      use observed <- result.try(
        command.context(id).state(
          command.KernelJobs(fn(jobs, live_job_count) {
            json.object([
              #("page", descriptor(declared_actions, jobs, live_job_count)),
              ..kernel.jobs_fields(jobs, live_job_count)
            ])
          }),
        )
        |> result.map_error(failure),
      )
      Ok(api.reply(200, observed))
    }
    _, ["sessions", _, "jobs", ..rest] if rest != ["recent"] -> {
      case req.method, job_route(path) {
        Post, Ok(#(id, job, "stop")) -> {
          use _ <- result.try(api.empty_body(req))
          use _ <- result.try(
            command.context(id).state(command.KernelStopJob(job))
            |> result.map_error(failure),
          )
          let _ =
            command.context(id).state(command.Note(
              "jobs",
              "stopped background job " <> job,
              "<system-note>background job "
                <> job
                <> " was stopped</system-note>",
            ))
          Ok(api.reply(200, json.object([#("stopped", json.string(job))])))
        }
        Get, Ok(#(id, job, "output")) -> {
          use offset <- result.try(case list.key_find(parameters, "offset") {
            Ok(_) ->
              api.integer_parameter(
                parameters,
                "offset",
                0,
                9_007_199_254_740_991,
              )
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
            command.context(id).state(
              command.KernelRead(fn(attached) {
                case attached {
                  Some(kernel) ->
                    from_book(
                      kernel,
                      fn() { job_book.read(kernel, job, offset, limit) },
                      fn() { job_book.saved_read(home, id, job, offset, limit) },
                    )
                  None -> job_book.saved_read(home, id, job, offset, limit)
                }
                |> result.map(job_book.page_json)
                |> result.map_error(refusal)
              }),
            )
            |> result.map_error(failure),
          )
          Ok(api.reply(200, page))
        }
        _, Ok(_) ->
          Error(api.Failure(405, "method_not_allowed", "unsupported job method"))
        _, Error(_) ->
          Error(api.Failure(404, "not_found", "job resource not found"))
      }
    }
    Get, ["sessions", id, "jobs", "recent"] -> {
      use jobs <- result.try(
        command.context(id).state(
          command.KernelRead(fn(attached) {
            case attached {
              Some(kernel) ->
                from_book(kernel, fn() { job_book.list(kernel) }, fn() {
                  job_book.saved_list(home, id)
                })
              // A released kernel's book, read from disk: viewing never boots one.
              None -> job_book.saved_list(home, id)
            }
            |> result.map(fn(jobs) { json.array(jobs, job_book.record_json) })
            |> result.map_error(refusal)
          }),
        )
        |> result.map_error(failure),
      )
      Ok(api.reply(200, json.object([#("items", jobs)])))
    }
    _, ["sessions", _, "jobs"] | _, ["sessions", _, "jobs", "recent"] ->
      Error(api.Failure(405, "method_not_allowed", "unsupported job method"))
    _, _ -> Error(api.Failure(404, "not_found", "job resource not found"))
  }
}

fn descriptor(
  declared_actions: client_api.Actions,
  jobs: List(kernel.Job),
  live_job_count: Option(Int),
) -> json.Json {
  let ordered = order_jobs(jobs)
  let count = case live_job_count {
    Some(n) -> n
    None -> list.count(jobs, fn(job) { job.parent_id == None })
  }
  client_api.page(client_api.Page(
    title: "jobs",
    summary: case count {
      1 -> "1 background job running"
      n -> int.to_string(n) <> " background jobs running"
    },
    empty_state: "no background jobs running",
    glance: None,
    actions: declared_actions,
    rows: list.map(ordered, fn(job) {
      let title = case job.command {
        "" -> "job " <> job.id
        cmd -> cmd
      }
      let labelled = case job.pid {
        Some(pid) -> title <> " · pid " <> int.to_string(pid)
        None -> title
      }
      let text = case job.parent_id {
        Some(_) -> "  └ " <> labelled
        None -> labelled
      }
      client_api.PageRow(
        id: job.id,
        text:,
        badge: None,
        tone: "active",
        detail: None,
        resource: json.null(),
      )
    }),
  ))
}

fn order_jobs(jobs: List(kernel.Job)) -> List(kernel.Job) {
  let ids = list.map(jobs, fn(job) { job.id })
  let roots =
    list.filter(jobs, fn(job) {
      case job.parent_id {
        Some(parent) -> !list.contains(ids, parent)
        None -> True
      }
    })
  list.flat_map(roots, fn(root) {
    let children = list.filter(jobs, fn(job) { job.parent_id == Some(root.id) })
    [root, ..children]
  })
}

fn actions(id: String) -> Result(client_api.Actions, String) {
  client_api.actions([
    client_api.Action(
      id: "stop",
      label: "stop",
      keyboard_hint: "ctrl+x",
      confirmation: Some("stop this background job?"),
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
        [action, ..segments]
          if { action == "stop" || action == "output" } && segments != []
        -> {
          let job =
            segments
            |> list.reverse
            |> list.map(fn(segment) {
              uri.percent_decode(segment) |> result.unwrap(segment)
            })
            |> string.join("/")
          Ok(#(id, job, action))
        }
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}
