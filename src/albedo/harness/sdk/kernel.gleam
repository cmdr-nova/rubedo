//// What the SDK and extensions see of a session's Python kernel: the handle
//// a tool context and a `command.KernelRead` carry, and the live background
//// jobs a `command.KernelJobs` projects. The kernel runtime under
//// `albedo/harness/kernel` owns the driver behind the handle and stays
//// private to core (robot-docs/extensions.md, "SDK imports and native
//// bindings").

import gleam/erlang/process.{type Pid}
import gleam/json
import gleam/option.{type Option}

/// A session's kernel, addressed by its driver's pid. An extension passes it
/// back to the host's kernel operations and never messages it.
pub type Kernel =
  Pid

/// A live background job. A `service` job was started to keep running, so
/// nothing waits on its end. `kind` is `cell` for a backgrounded cell and
/// `command` for a program, and `parent_id` names the backgrounded cell that
/// started a command.
pub type Job {
  Job(
    id: String,
    pid: Option(Int),
    command: String,
    service: Bool,
    kind: String,
    parent_id: Option(String),
    started_at: Int,
  )
}

pub fn job_json(job: Job) -> json.Json {
  json.object([
    #("id", json.string(job.id)),
    #("pid", json.nullable(job.pid, json.int)),
    #("command", json.string(job.command)),
    #("kind", json.string(job.kind)),
    #("parent_id", json.nullable(job.parent_id, json.string)),
    #("started_at", json.int(job.started_at)),
  ])
}
