//// One trusted CPython process per session. POSIX, Python 3.11+.

import albedo/clock
import albedo/harness/kernel/driver
import albedo/harness/kernel/environment
import albedo/harness/kernel/link
import albedo/harness/kernel/python_tree
import albedo/harness/kernel/spare
import albedo/harness/kernel/supervision.{type Remote, Remote}
import albedo/harness/location
import albedo/harness/sdk/ids
import albedo/harness/sdk/image
import albedo/harness/sdk/settings
import albedo/harness/sdk/store
import albedo/harness/ssh
import albedo/openai_api/types
import albedo/text_scalars
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A kernel's driver (`kernel/driver.gleam`), addressed by its pid.
pub type Kernel =
  driver.Kernel

pub type Spare =
  spare.Spare

/// Last published live cells and jobs; unknown never means idle.
pub fn live_work(kernel: Kernel) -> Result(Int, Nil) {
  driver.live_work(kernel)
}

/// Whether the kernel holds more than its memory cap.
pub fn bloated(kernel: Kernel) -> Bool {
  driver.bloated(kernel)
}

/// A spare for `owner` that has imported `modules` (`albedo_plugins` names).
pub fn start_spare(
  owner: process.Pid,
  modules: List(String),
) -> Result(Spare, Error) {
  driver.start_spare(owner, modules) |> result.map_error(from_driver)
}

pub fn stop_spare(spare: Spare) -> Result(Nil, String) {
  driver.stop_spare(spare)
}

pub fn spare_current(spare: Spare) -> Bool {
  driver.spare_current(spare)
}

pub type Observation {
  Observation(
    instance_id: String,
    build: Option(String),
    linked: Bool,
    stale: Option(Stale),
    live_job_count: Int,
    job_ids: List(String),
    running_jobs: List(Job),
    /// Awaited remote jobs the remote plugin counted but did not list, which
    /// leaves them out of `running_jobs`.
    awaited_remote_jobs: Int,
    /// Connected after a restart, but the kernel has not said hello: it is
    /// running something that holds it (not stopped, not gone).
    busy: Bool,
  )
}

pub fn observation(kernel: Kernel) -> Result(Observation, Nil) {
  driver.observation(kernel) |> result.map(observed)
}

/// The run jobs that will wake their session: every listed command job not
/// started as a service, local or remote. Callers ask this instead of reading
/// `service` or `kind` themselves.
pub fn awaited_jobs(observed: Observation) -> List(Job) {
  list.filter(observed.running_jobs, fn(job) {
    !job.service && job.kind != "cell"
  })
}

/// Whether the kernel runs a job that will wake its session.
pub fn awaits_jobs(observed: Observation) -> Bool {
  observed.awaited_remote_jobs > 0 || awaited_jobs(observed) != []
}

pub type Error {
  Unavailable(String)
  Busy
  Lost
  Invalid(String)
  /// The cell outlived its deadline while the kernel was out of reach. It
  /// keeps running there; its result is journaled when the kernel is back.
  Detached
}

pub type Status {
  Succeeded
  Failed
  Interrupted
  Backgrounded
}

/// The wire name of a cell result's status.
pub fn status_name(status: Status) -> String {
  case status {
    Succeeded -> "ok"
    Failed -> "error"
    Interrupted -> "interrupted"
    Backgrounded -> "backgrounded"
  }
}

pub type Outcome {
  Outcome(
    id: String,
    status: Status,
    output: String,
    value: String,
    truncated: Bool,
    /// Images the cell returned with show_image, read from their own headers.
    images: List(types.Image),
    /// Why an image the kernel sent could not be read; it is never sent on.
    image_errors: List(String),
    /// Wall seconds the cell ran; unknown for cells journaled before timing.
    duration: Option(Float),
  )
}

/// A remote workspace's host as a boot finds it: probed now, or out of reach
/// and known only by name, which still lets a recorded kernel be attached
/// once ssh is back.
type Reach {
  Probed(Remote)
  Unprobed(target: String)
}

fn start_native(boot: driver.Boot) -> Result(Kernel, Error) {
  driver.start(boot) |> result.map_error(from_driver)
}

/// A soft interrupt preserves variables; a forced stop returns Lost.
pub fn execute(
  kernel: Kernel,
  id: String,
  code: String,
  timeout_ms: Int,
) -> Result(Outcome, Error) {
  run(kernel, id, code, timeout_ms, False, types.any_images, False, None)
  |> result.map(fn(ran) { ran.0 })
}

/// `images` are the session provider's limits: `show_image` refuses an image
/// over them, or any image for a model that reads text only, at the call, so
/// the cell fails where the model can see why.
/// A failed cell also names the saved cell the error came from, which is a
/// `cells.run` copy when the failure was nested. With `save`, the cell row is
/// written in the commit that saves the frame executing it instead of before.
pub fn execute_saved(
  kernel: Kernel,
  id: String,
  code: String,
  timeout_ms: Int,
  images: types.ImageLimits,
  snapshots: Bool,
  save: Bool,
) -> Result(#(Outcome, Option(String)), Error) {
  let save = case save {
    True -> Some(code)
    False -> None
  }
  run(kernel, id, code, timeout_ms, True, images, snapshots, save)
}

fn run(
  kernel: Kernel,
  id: String,
  code: String,
  timeout_ms: Int,
  durable: Bool,
  images: types.ImageLimits,
  snapshots: Bool,
  save: Option(String),
) -> Result(#(Outcome, Option(String)), Error) {
  let size = string.byte_size(code)
  case timeout_ms < 1 || timeout_ms > 3_600_000 || size > 1_048_576 {
    True ->
      Error(Invalid("cell must be <= 1 MiB; timeout must be 1..3600000 ms"))
    False -> {
      let command =
        json.object([
          #("type", json.string("execute")),
          #("id", json.string(id)),
          #("code", json.string(code)),
          #("durable", json.bool(durable)),
          #("max_edge", json.int(images.max_edge)),
          #("text_only", json.bool(images.max_images == Some(0))),
          #("snapshots", json.bool(snapshots)),
          #("timeout_ms", json.int(timeout_ms)),
        ])
        |> json.to_string
      use response <- result.try(execute_native(
        kernel,
        id,
        command,
        timeout_ms,
        save,
      ))
      let decoder = {
        use outcome <- decode.then(outcome_decoder())
        use failed <- decode.optional_field(
          "failed",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(outcome, failed))
      }
      json.parse(response, decoder)
      |> result.replace_error(Unavailable("invalid kernel response"))
    }
  }
}

/// What the kernel holds for a cell whose call a daemon restart cut off: its
/// result, or a backgrounded one when it still runs (the kernel wakes the
/// session when it ends). None when it knows no such cell, does not answer
/// before the `open_claims` deadline, or is out of reach or on another
/// bundle, which would end its link on a frame it does not know.
pub fn claim(kernel: Kernel, id: String) -> Option(Outcome) {
  let current = case stale(kernel) {
    Some(Bundle) | Some(Protocol) -> False
    _ -> True
  }
  let linked = case observation(kernel) {
    Ok(observed) -> observed.linked
    Error(_) -> False
  }
  let done =
    decode.optional_field(
      "done",
      None,
      decode.map(outcome_decoder(), Some),
      decode.success,
    )
  use <- bool.guard(!current || !linked, None)
  case claim_native(kernel, id) {
    Ok(reply) -> json.parse(reply, done) |> result.unwrap(None)
    Error(_) -> None
  }
}

/// Starts the deadline every `claim` until the next call shares: at most a
/// second, so a recovery of many calls still waits that long once.
pub fn open_claims(kernel: Kernel) -> Nil {
  driver.open_claims(kernel)
}

fn claim_native(kernel: Kernel, id: String) -> Result(String, String) {
  driver.cell_claim(kernel, id)
}

fn execute_native(
  kernel: Kernel,
  id: String,
  command: String,
  timeout_ms: Int,
  save: Option(String),
) -> Result(String, Error) {
  driver.execute(kernel, id, command, timeout_ms, save)
  |> result.map_error(from_driver)
}

/// Names carried across a kernel's life: saved or restored, and those that could not be.
pub type Saved {
  Saved(
    names: List(String),
    missed: List(#(String, String)),
    engine: String,
    defs: List(String),
    largest: List(#(String, Int)),
    /// Retained cell output and job book that did not come back; `None` for a
    /// state saved before the kernel reported it.
    output_lost: Option(List(String)),
  )
}

/// Write the namespace to path. The kernel must be idle; a busy kernel answers Busy.
pub fn snapshot(
  kernel: Kernel,
  path: String,
  timeout_ms: Int,
) -> Result(Saved, Error) {
  state(kernel, "snapshot", path, timeout_ms)
}

/// Revive a namespace written earlier. A missing file is an ordinary Invalid error.
pub fn restore(
  kernel: Kernel,
  path: String,
  timeout_ms: Int,
) -> Result(Saved, Error) {
  state(kernel, "restore", path, timeout_ms)
}

fn state(
  kernel: Kernel,
  kind: String,
  path: String,
  timeout_ms: Int,
) -> Result(Saved, Error) {
  let command =
    json.object([
      #("type", json.string(kind)),
      #("id", json.string(kind)),
      #("path", json.string(path)),
    ])
    |> json.to_string
  use response <- result.try(execute_native(
    kernel,
    kind,
    command,
    timeout_ms,
    None,
  ))
  json.parse(response, decode.field("state", saved_decoder(), decode.success))
  |> result.replace_error(Unavailable("invalid kernel response"))
  |> result.flatten
}

fn saved_decoder() -> decode.Decoder(Result(Saved, Error)) {
  let entry = {
    use name <- decode.field("name", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(name, reason))
  }
  let names = decode.list(decode.string)
  let entries = decode.list(entry)
  let largest_entry = {
    use name <- decode.field("name", decode.string)
    use bytes <- decode.field("bytes", decode.int)
    decode.success(#(name, bytes))
  }
  use saved <- decode.optional_field("saved", [], names)
  use restored <- decode.optional_field("restored", [], names)
  use skipped <- decode.optional_field("skipped", [], entries)
  use failed <- decode.optional_field("failed", [], entries)
  use engine <- decode.optional_field("engine", "", decode.string)
  use defs <- decode.optional_field("defs", [], names)
  use largest <- decode.optional_field(
    "largest",
    [],
    decode.list(largest_entry),
  )
  use output_lost <- decode.optional_field(
    "output_lost",
    None,
    decode.map(names, Some),
  )
  use failure <- decode.optional_field("error", "", decode.string)
  decode.success(case failure {
    "" ->
      Ok(Saved(
        list.append(saved, restored),
        list.append(skipped, failed),
        engine,
        defs,
        largest,
        output_lost,
      ))
    message -> Error(Invalid(message))
  })
}

/// The kernel's own process id, for supervision and memory accounting.
pub fn os_pid(kernel: Kernel) -> Result(Int, Nil) {
  driver.os_pid(kernel)
}

/// A live background job. A `service` job was started to keep running, so
/// nothing waits on its end.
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

/// Live background jobs the kernel still supervises, local groups plus remote
/// jobs its remote plugin reported. Zero when the kernel cannot answer.
pub fn job_count(kernel: Kernel) -> Int {
  driver.job_count(kernel)
}

/// Stop one background job's process group.
pub fn stop_job(kernel: Kernel, id: String) -> Result(Nil, String) {
  driver.stop_job(kernel, id)
}

pub fn interrupt(kernel: Kernel) -> Nil {
  driver.interrupt(kernel)
}

/// End the kernel and every process group it owns. An error names what survived.
pub fn stop(kernel: Kernel) -> Result(Nil, String) {
  driver.stop(kernel)
}

pub fn stop_jobs(kernel: Kernel) -> Result(List(String), String) {
  driver.stop_jobs(kernel)
}

fn stop_recorded_native(
  record: link.Record,
  remote: Option(Remote),
) -> Result(Nil, String) {
  driver.stop_recorded(record, remote)
}

/// Supervise a saved namespace directly; never boot or prepare one to delete it.
pub fn stop_recorded(
  store: store.Store,
  session: String,
) -> Result(Nil, String) {
  use published <- result.try(link.lookup(store, session))
  use stages <- result.try(link.stages(store))
  let records =
    list.append(
      option.values([published]),
      list.filter(stages, fn(record) { record.session == session }),
    )
  list.try_each(records, stop_recorded_instance(store, _))
}

pub fn stop_recorded_instance(
  store: store.Store,
  record: link.Record,
) -> Result(Nil, String) {
  let remote = case location.parse(record.cwd) {
    Ok(location.Remote(..) as at) -> {
      use target <- result.try(
        location.ssh_target(at)
        |> result.replace_error("invalid recorded remote location"),
      )
      use #(home, _) <- result.try(
        string.split_once(record.run_dir, remote_runs <> "/")
        |> result.replace_error("invalid recorded remote run directory"),
      )
      ssh.offline(target, home)
      |> result.map(fn(commands) { Some(Remote(commands, target)) })
    }
    Ok(location.Local(_)) -> Ok(None)
    Error(_) -> Error("invalid recorded kernel location")
  }
  use remote <- result.try(remote)
  use _ <- result.try(stop_recorded_native(record, remote))
  link.forget(store, record)
}

/// End the kernels orphaned for at least the idle limit (scaled like the
/// sweep's timer), and any past the newest `link.orphans_kept` now: the
/// signal ladder on the recorded kernel and job groups, then the run
/// directory. A failed stop keeps the orphan for the next sweep, unless it is
/// past the cap.
pub fn reap_orphans(store: store.Store, idle_ms: Int) -> Nil {
  let now = clock.system_ms()
  let limit = clock.delay_ms(idle_ms)
  link.orphans(store)
  |> list.index_map(fn(orphan, index) {
    let #(record, orphaned_at) = orphan
    let surplus = index >= link.orphans_kept
    case surplus || now - orphaned_at >= limit {
      False -> Nil
      True -> {
        let stopped = stop_recorded_native(record, None)
        io.println_error(
          "kernel orphan "
          <> record.kernel
          <> case stopped {
            Ok(_) -> ": ended"
            Error(reason) -> ": could not be ended: " <> reason
          },
        )
        case stopped, surplus {
          Error(_), False -> Nil
          _, _ -> {
            let _ = link.forget_orphan(store, record)
            Nil
          }
        }
      }
    }
  })
  Nil
}

/// Let go of the kernel without ending it, as a daemon that is shutting down
/// does: it keeps its namespace and jobs for its grace period, and the next
/// `open` for its session attaches to it again.
pub fn detach(kernel: Kernel) -> Nil {
  driver.detach(kernel)
}

/// Swap the live host RPC closure: a refreshed extension snapshot rebinds the
/// routes Python reaches without restarting the kernel, so skills.read and its
/// sibling routes resolve against the new catalog immediately. A host call
/// already in flight finishes on the routes it captured.
pub fn rebind(
  kernel: Kernel,
  host: fn(String, Dynamic) -> String,
) -> Result(Nil, Error) {
  driver.rebind(kernel, host) |> result.map_error(from_driver)
}

/// Drain up to 100 background completion notifications.
pub fn events(kernel: Kernel) -> List(String) {
  driver.events(kernel)
}

/// Run `notify` when this kernel's job facts change. The closure runs in the
/// port owner, which sees every job frame: it says a job started or ended, and
/// the caller re-observes rather than trusting a payload it did not measure.
pub fn watch(kernel: Kernel, notify: fn() -> Nil) -> Nil {
  driver.watch(kernel, notify)
}

pub fn unwatch(kernel: Kernel) -> Nil {
  driver.unwatch(kernel)
}

pub fn alive(kernel: Kernel) -> Bool {
  driver.alive(kernel)
}

pub fn outcome_decoder() -> decode.Decoder(Outcome) {
  use id <- decode.field("id", decode.string)
  use status <- decode.field("status", decode.string)
  use output <- decode.field("output", decode.string)
  use value <- decode.field("value", decode.string)
  use truncated <- decode.field("truncated", decode.bool)
  use encoded <- decode.optional_field("images", [], decode.list(decode.string))
  use duration <- decode.optional_field(
    "duration",
    None,
    decode.map(decode.float, Some),
  )
  let #(images, image_errors) = read_images(encoded)
  let outcome = Outcome(
    id,
    _,
    output,
    value,
    truncated,
    images,
    image_errors,
    duration,
  )
  case status {
    "ok" -> decode.success(outcome(Succeeded))
    "error" -> decode.success(outcome(Failed))
    "interrupted" -> decode.success(outcome(Interrupted))
    "backgrounded" -> decode.success(outcome(Backgrounded))
    _ -> decode.failure(outcome(Failed), "cell status")
  }
}

/// One unreadable image costs only itself, not the cell's whole result.
/// Both lists keep the order the cell showed its images in.
fn read_images(encoded: List(String)) -> #(List(types.Image), List(String)) {
  let #(images, errors) =
    encoded
    |> list.index_map(fn(data, index) {
      image.from_base64(data)
      |> result.map_error(fn(reason) {
        "image " <> int.to_string(index + 1) <> ": " <> reason
      })
    })
    |> result.partition
  // result.partition returns both lists reversed.
  #(list.reverse(images), list.reverse(errors))
}

/// A kernel no session will look for again.
pub fn local_with_plugins(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(Kernel, Error) {
  open(store, "local-" <> ids.random_hex(16), cwd, host, modules)
  |> result.map(fn(opened) { opened.0 })
}

fn paths() -> Result(#(String, String), Error) {
  python_tree.paths()
  |> result.map_error(fn(missing) {
    let python_tree.Unavailable(reason) = missing
    Unavailable(reason)
  })
}

/// The last python tree a fresh local kernel started cleanly from, saved
/// under the home, when it differs from the daemon's tree as it reads now.
fn fallback_paths() -> Result(#(String, String), Nil) {
  python_tree.fallback_paths()
}

/// Seconds a kernel outlives its last attach: ALBEDO_KERNEL_GRACE_SECONDS,
/// else an hour.
fn grace() -> Int {
  environment.grace()
}

/// How `open` came by the session's kernel.
pub type Opened {
  /// The recorded kernel answered: its namespace is the one the session left.
  Attached
  /// A new kernel booted. `lost_jobs` are the `#(id, command)` the recorded
  /// one was running when it was found gone, which ended with it, or, when
  /// `unreachable`, when no attach could reach it: it was orphaned instead.
  /// `fallback` is why the daemon's python tree failed at startup when the
  /// kernel had to start from the last tree that booted instead.
  Booted(
    lost_jobs: List(#(String, String)),
    loss_reason: Option(String),
    unreachable: Bool,
    fallback: Option(String),
  )
}

/// The session's kernel: the one it recorded, attached again, when that one
/// is still alive, otherwise a fresh one.
pub fn open(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(#(Kernel, Opened), Error) {
  open_with_spare(store, session, cwd, host, modules, None)
}

/// Open the session's kernel, consuming the supplied spare on every outcome.
/// A spare that cannot be stopped fails the open, and the kernel it booted is
/// stopped.
pub fn open_with_spare(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  spare: Option(Spare),
) -> Result(#(Kernel, Opened), Error) {
  let opened = open_inner(store, session, cwd, host, modules, spare)
  let cleanup = case spare {
    Some(spare) -> stop_spare(spare)
    None -> Ok(Nil)
  }
  case cleanup, opened {
    Ok(_), _ -> opened
    Error(reason), Ok(#(kernel, _)) -> {
      let _ = stop(kernel)
      Error(Unavailable("spare cleanup failed: " <> reason))
    }
    Error(reason), Error(_) ->
      Error(Unavailable("spare cleanup failed: " <> reason))
  }
}

fn open_inner(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  spare: Option(Spare),
) -> Result(#(Kernel, Opened), Error) {
  use _ <- result.try(
    reconcile_stages(store, session) |> result.map_error(Unavailable),
  )
  let wanted = modules
  use #(modules, runs, boot) <- result.try(booter_with_spare(
    store,
    cwd,
    host,
    modules,
    spare,
    paths(),
  ))
  case reattach(store, session, cwd, modules, boot) {
    Ok(kernel) -> Ok(#(kernel, Attached))
    Error(Nil) -> {
      // Read first: the new kernel's record clears what these hold.
      let #(lost_jobs, loss_reason, unreachable) = case
        link.orphaned(store, session)
      {
        Some(jobs) -> #(jobs, None, True)
        None -> {
          let #(jobs, reason) = link.lost_with_reason(store, session)
          #(jobs, reason, False)
        }
      }
      let booted = fn(value: #(Kernel, link.Record), fallback) {
        #(value.0, Booted(lost_jobs, loss_reason, unreachable, fallback))
      }
      case boot_fresh(store, session, cwd, modules, runs, boot, False) {
        Ok(value) -> Ok(booted(value, None))
        Error(Unavailable(reason)) as failed ->
          case fallback_booter(store, cwd, host, wanted) {
            Error(Nil) -> result.map(failed, booted(_, None))
            Ok(#(modules, runs, boot)) -> {
              // Startup can fail after learning a fork's identity. Confirm its
              // recorded cleanup before replacing it with the fallback tree.
              use _ <- result.try(
                stop_recorded(store, session) |> result.map_error(Unavailable),
              )
              io.println_error(
                "kernel for "
                <> session
                <> " failed to start from the current python tree ("
                <> reason
                <> "); starting it from the last tree that booted",
              )
              case boot_fresh(store, session, cwd, modules, runs, boot, False) {
                Ok(value) -> Ok(booted(value, Some(reason)))
                Error(_) -> result.map(failed, booted(_, None))
              }
            }
          }
        Error(error) -> Error(error)
      }
    }
  }
}

/// How to boot a local kernel from the last python tree a fresh kernel
/// started cleanly from, for a fresh boot the current tree just failed. A
/// remote kernel runs the bundle staged on its host, so it has none. The boot
/// claims the saved tree before it starts, so pruning spares it while the
/// kernel lives, and fails when pruning took it first.
fn fallback_booter(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(
  #(
    String,
    Result(String, Error),
    fn(link.Record, Bool) -> Result(Kernel, Error),
  ),
  Nil,
) {
  case location.parse(cwd) {
    Ok(location.Remote(..)) -> Error(Nil)
    _ -> {
      use found <- result.try(fallback_paths())
      use #(modules, runs, boot) <- result.map(
        booter_with_spare(store, cwd, host, modules, None, Ok(found))
        |> result.replace_error(Nil),
      )
      #(modules, runs, fn(record: link.Record, fresh) {
        use _ <- result.try(
          python_tree.claim(found.1, record.run_dir)
          |> result.map_error(Unavailable),
        )
        boot(record, fresh)
      })
    }
  }
}

/// Prepare a replacement beside the currently published namespace.
pub fn stage(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(#(Kernel, link.Record), Error) {
  use _ <- result.try(
    reconcile_stages(store, session) |> result.map_error(Unavailable),
  )
  use #(modules, runs, boot) <- result.try(booter(store, cwd, host, modules))
  boot_fresh(store, session, cwd, modules, runs, boot, True)
}

fn boot_fresh(
  store: store.Store,
  session: String,
  cwd: String,
  modules: String,
  runs: Result(String, Error),
  boot: fn(link.Record, Bool) -> Result(Kernel, Error),
  staged: Bool,
) -> Result(#(Kernel, link.Record), Error) {
  use runs <- result.try(runs)
  let kernel = text_scalars.take(ids.random_hex(16), 16)
  let record =
    link.Record(
      session: session,
      kernel: kernel,
      token: ids.random_hex(16),
      run_dir: runs <> "/" <> kernel,
      cwd: cwd,
      modules: modules,
      out_seq: 0,
      owned: "{}",
    )
  use _ <- result.try(
    case staged {
      False -> link.create(store, record)
      True -> link.stage(store, record)
    }
    |> result.map_error(Unavailable),
  )
  case boot(record, True) {
    Ok(kernel) -> Ok(#(kernel, record))
    Error(error) -> {
      let cleanup = {
        use records <- result.try(link.stages(store))
        case list.find(records, fn(item) { item.kernel == record.kernel }) {
          Ok(saved) -> stop_recorded_instance(store, saved)
          Error(_) -> Ok(Nil)
        }
      }
      case cleanup {
        Ok(_) -> Error(error)
        Error(reason) ->
          Error(Unavailable(
            describe(error) <> "; staged cleanup failed: " <> reason,
          ))
      }
    }
  }
}

/// The session's recorded kernel attached again, never a fresh one.
pub fn resume(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Option(Kernel) {
  case booter(store, cwd, host, modules) {
    Ok(#(modules, _, boot)) ->
      reattach(store, session, cwd, modules, boot) |> option.from_result
    Error(_) -> None
  }
}

/// Every session with a recorded kernel, and the workspace it booted in.
/// Sessions of kernels nobody looks for again are left to their grace.
pub fn recorded(store: store.Store) -> List(#(String, String)) {
  link.all(store)
  |> list.filter(fn(record) { !string.starts_with(record.session, "local-") })
  |> list.map(fn(record) { #(record.session, record.cwd) })
}

/// How to start or attach to a kernel for this workspace and module set,
/// with the modules as the record stores them and the directory new run
/// directories go under (an error when a fresh kernel can't boot there now).
fn booter(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(
  #(
    String,
    Result(String, Error),
    fn(link.Record, Bool) -> Result(Kernel, Error),
  ),
  Error,
) {
  booter_with_spare(store, cwd, host, modules, None, paths())
}

fn booter_with_spare(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  spare: Option(Spare),
  paths: Result(#(String, String), Error),
) -> Result(
  #(
    String,
    Result(String, Error),
    fn(link.Record, Bool) -> Result(Kernel, Error),
  ),
  Error,
) {
  use #(python, bridge) <- result.try(paths)
  use #(path, runs, reach) <- result.try(place(cwd))
  let modules = json.to_string(json.array(modules, json.string))
  Ok(
    #(modules, runs, fn(record: link.Record, fresh) {
      use remote <- result.try(reached(reach, record))
      start_native(driver.Boot(
        owner: store.owner(store),
        python: python,
        bridge: bridge,
        cwd: path,
        host: host,
        modules: modules,
        link: link.bind(store, record),
        run_dir: record.run_dir,
        kernel: record.kernel,
        token: record.token,
        grace: grace(),
        out_seq: record.out_seq,
        owned: record.owned,
        fresh: fresh,
        remote: remote,
        spare: spare,
      ))
    }),
  )
}

/// The recorded kernel, when it still answers and still fits this session.
/// One that is gone leaves the jobs that ended with it in the link's ledger.
fn reattach(
  store: store.Store,
  session: String,
  cwd: String,
  modules: String,
  boot: fn(link.Record, Bool) -> Result(Kernel, Error),
) -> Result(Kernel, Nil) {
  case link.find(store, session) {
    None -> Error(Nil)
    Some(record) ->
      case boot(record, False) {
        // Gone: no kernel at its socket, or one that refused its token. The
        // port owner forgets what it found gone. Any other failure proves
        // nothing, so the record stays for the kernel's next attach.
        Error(Lost) -> {
          case link.lost_with_reason(store, record.session) {
            #([], None) -> link.lose(store, record)
            _ -> Nil
          }
          let _ = link.forget(store, record)
          Error(Nil)
        }
        Error(_) -> Error(Nil)
        Ok(kernel) if record.cwd == cwd && record.modules == modules ->
          Ok(kernel)
        // Another module set: kept, like an older bundle, and swapped at the
        // session's next idle moment so its variables come along.
        Ok(kernel) if record.cwd == cwd -> {
          mark_stale(kernel, Modules)
          Ok(kernel)
        }
        // Another workspace is a move, which never keeps the namespace.
        Ok(kernel) -> {
          io.println_error(
            "kernel "
            <> record.kernel
            <> " belongs to another workspace; replacing it",
          )
          link.lose(store, record)
          let _ = stop(kernel)
          Error(Nil)
        }
      }
  }
}

/// Where a workspace's kernel runs: the directory it starts in, the root
/// its run directories go under, and the host when that is not this
/// machine. A remote host is probed (or its recent probe reused) first, so
/// the bundle is staged there before the bridge needs it. A host out of
/// reach still lets a recorded kernel be attached; only a fresh boot needs
/// it now, and one that can never run a kernel refuses outright.
fn place(
  cwd: String,
) -> Result(#(String, Result(String, Error), Option(Reach)), Error) {
  case location.parse(cwd) {
    Ok(location.Remote(path:, ..) as at) -> {
      use target <- result.try(
        location.ssh_target(at)
        |> result.replace_error(Invalid("not a remote location")),
      )
      case ssh.ready(target, ssh.boot_wait_ms) {
        Ok(host) -> {
          let remote = Remote(host.commands, target)
          Ok(#(path, Ok(host.home <> remote_runs), Some(Probed(remote))))
        }
        Error(ssh.Unsupported(_) as failure) ->
          Error(Unavailable(ssh.describe(target, failure)))
        Error(failure) -> {
          let fresh = Error(Unavailable(ssh.describe(target, failure)))
          Ok(#(path, fresh, Some(Unprobed(target))))
        }
      }
    }
    _ -> Ok(#(cwd, Ok(settings.home() <> "/run"), None))
  }
}

/// Run directories under a remote home.
const remote_runs = "/.albedo-remote/run"

/// The remote a boot uses. A host out of reach is rebuilt from the record:
/// its run directory names the home, so the commands need no probe, and
/// the port owner keeps trying until ssh is back.
fn reached(
  reach: Option(Reach),
  record: link.Record,
) -> Result(Option(Remote), Error) {
  case reach {
    None -> Ok(None)
    Some(Probed(remote)) -> Ok(Some(remote))
    Some(Unprobed(target)) -> {
      use #(home, _) <- result.try(
        string.split_once(record.run_dir, remote_runs <> "/")
        |> result.replace_error(Unavailable("can't reach " <> target)),
      )
      ssh.offline(target, home)
      |> result.map(fn(commands) { Some(Remote(commands, target)) })
      |> result.map_error(Unavailable)
    }
  }
}

/// Whether the session has a kernel on record, which a turn may wait to
/// attach to again even while its host is out of reach.
pub fn recorded_for(store: store.Store, session: String) -> Bool {
  option.is_some(link.find(store, session))
}

/// Why a kernel should give way to a current one.
pub type Stale {
  /// It runs another python bundle than the daemon's.
  Bundle
  /// It booted with another module set than its session has now.
  Modules
  /// It speaks another session protocol; only its frozen frames still work.
  Protocol
}

/// Why this kernel should be swapped; None while it is current.
pub fn stale(kernel: Kernel) -> Option(Stale) {
  driver.stale(kernel) |> option.map(stale_of)
}

pub fn mark_stale(kernel: Kernel, reason: Stale) -> Nil {
  driver.mark_stale(kernel, case reason {
    Bundle -> driver.Bundle
    Modules -> driver.Modules
    Protocol -> driver.Protocol
  })
}

/// What a swap carried: the names restored and those that were not, with why.
pub type Carried {
  Carried(reason: Stale, saved: Saved, stopped_jobs: List(String))
}

/// Replace a stale kernel with a fresh one on the current bundle and module
/// set, carrying its namespace: a snapshot in its own run directory, a fresh
/// kernel, a restore, then the old kernel and whatever jobs it still had end.
/// A busy kernel (a cell still running) answers Busy and stays; so does one
/// whose namespace could not be written, unless it speaks another protocol,
/// which is replaced with nothing carried.
pub type UpgradeFailure {
  UpgradeFailure(reason: Error, stopped_jobs: List(String))
}

pub fn upgrade(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  old: Kernel,
) -> Result(#(Kernel, Carried), UpgradeFailure) {
  let prepared = {
    use reason <- result.try(
      stale(old) |> option.to_result(Invalid("the kernel is current")),
    )
    use record <- result.try(
      link.lookup(store, session) |> result.map_error(Unavailable),
    )
    use record <- result.try(
      record
      |> option.to_result(Unavailable("the session has no recorded kernel")),
    )
    let path = record.run_dir <> "/namespace.state"
    use saved <- result.try(case snapshot(old, path, state_timeout), reason {
      Ok(saved), _ -> Ok(Some(saved))
      Error(_), Protocol -> Ok(None)
      Error(error), _ -> Error(error)
    })
    use staged <- result.try(stage(store, session, cwd, host, modules))
    Ok(#(reason, path, saved, staged))
  }
  use #(reason, path, saved, #(kernel, staged)) <- result.try(
    prepared |> result.map_error(fn(error) { UpgradeFailure(error, []) }),
  )
  let validated = {
    use observed <- result.try(
      observation(kernel)
      |> result.replace_error(Unavailable(
        "staged kernel observation unavailable",
      )),
    )
    use _ <- result.try(case observed.linked && observed.stale == None {
      True -> Ok(Nil)
      False ->
        Error(Unavailable("replacement kernel is not current and attached"))
    })
    use restored <- result.try(case saved {
      None ->
        Ok(Saved(
          [],
          [#("namespace", "the old kernel could not save it")],
          "",
          [],
          [],
          None,
        ))
      Some(snapshot) ->
        restore(kernel, path, state_timeout)
        |> result.map(fn(restored) {
          Saved(
            ..restored,
            // The restore reports the save's skips again.
            missed: list.unique(list.append(snapshot.missed, restored.missed)),
            largest: snapshot.largest,
          )
        })
    })
    use _ <- result.try(
      link.ready(store, staged) |> result.map_error(Unavailable),
    )
    Ok(restored)
  }
  let completed = {
    use restored <- result.try(
      validated |> result.map_error(fn(error) { UpgradeFailure(error, []) }),
    )
    use stopped <- result.try(
      stop_jobs(old)
      |> result.map_error(fn(reason) { UpgradeFailure(Unavailable(reason), []) }),
    )
    use _ <- result.try(
      link.publish(store, staged)
      |> result.map_error(fn(reason) {
        UpgradeFailure(Unavailable(reason), stopped)
      }),
    )
    Ok(#(kernel, Carried(reason, restored, stopped)))
  }
  case completed {
    Ok(value) -> Ok(value)
    Error(failure) ->
      case stop(kernel) {
        Ok(_) -> Error(failure)
        Error(cleanup) ->
          Error(UpgradeFailure(
            Unavailable(
              describe(failure.reason)
              <> "; replacement cleanup failed: "
              <> cleanup,
            ),
            failure.stopped_jobs,
          ))
      }
  }
}

/// A failed replacement may have left a staged process whose shutdown was
/// not confirmed. Reap it before another boot can replace its durable identity.
fn reconcile_stages(
  storage: store.Store,
  session: String,
) -> Result(Nil, String) {
  use tables <- result.try(store.read(
    storage,
    "SELECT name FROM sqlite_master WHERE type='table' AND name='kernel_stages'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  use stages <- result.try(case tables {
    [] -> Ok([])
    _ -> link.stages(storage)
  })
  stages
  |> list.filter(fn(record) { record.session == session })
  |> list.try_each(stop_recorded_instance(storage, _))
}

/// Reap unpublished candidates left by a daemon that stopped during staging.
/// A ready candidate whose old link is absent was published by link.apply.
pub fn recover_staged(storage: store.Store) -> Result(Nil, String) {
  use stages <- result.try(link.stages(storage))
  list.try_each(stages, stop_recorded_instance(storage, _))
}

const state_timeout = 30_000

fn describe(error: Error) -> String {
  case error {
    Unavailable(message) | Invalid(message) -> message
    Busy -> "the kernel was busy"
    Lost -> "the kernel was lost"
    Detached -> "the kernel was out of reach"
  }
}

/// The kernel's types are this module's public contract. The driver keeps
/// its own, so it can sit below the modules that import this one.
fn from_driver(error: driver.Error) -> Error {
  case error {
    driver.Unavailable(message) -> Unavailable(message)
    driver.Busy -> Busy
    driver.Lost -> Lost
    driver.Invalid(message) -> Invalid(message)
    driver.Detached -> Detached
  }
}

fn stale_of(stale: driver.Stale) -> Stale {
  case stale {
    driver.Bundle -> Bundle
    driver.Modules -> Modules
    driver.Protocol -> Protocol
  }
}

fn observed(observation: driver.Observation) -> Observation {
  Observation(
    instance_id: observation.instance_id,
    build: observation.build,
    linked: observation.linked,
    stale: option.map(observation.stale, stale_of),
    live_job_count: observation.live_job_count,
    job_ids: observation.job_ids,
    running_jobs: list.map(observation.running_jobs, fn(job) {
      Job(
        id: job.id,
        pid: job.pid,
        command: job.command,
        service: job.service,
        kind: job.kind,
        parent_id: job.parent_id,
        started_at: job.started_at,
      )
    }),
    awaited_remote_jobs: observation.awaited_remote_jobs,
    busy: observation.busy,
  )
}
