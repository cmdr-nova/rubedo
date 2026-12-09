//// The process that owns one kernel: its connection, sequencing, job
//// ownership, liveness probes, and checked cleanup.
////
//// The kernel runs detached, in its own session, listening on a unix socket
//// in its run directory (`albedo_link.py`). A local kernel is reached
//// through a relay process (`launch.relay`) that speaks as a port would. A
//// remote kernel, or one whose socket path is too long to connect to, is
//// reached through a bridge port (`albedo_bridge.py`) that copies the same
//// 4-byte-framed messages. Either can die, here or over ssh, without the
//// kernel or its jobs noticing. Every frame after the attach handshake is
//// wrapped as `{seq, ack, frame}` (`wire.gleam`): what this side sends is
//// persisted through the session link until the kernel acknowledges it, and
//// a reattach resends the rest. A kernel frame already seen is dropped.
////
//// The kernel owns the process group of every job it starts. The driver
//// records the groups the kernel reports, so it can still end them when the
//// kernel cannot (`supervision.gleam`).
////
//// While the kernel has work, the driver probes it with `{"ping": n}`,
//// which the link's reader thread answers whenever it can take the GIL.
//// Unanswered pings are explained by the process itself to the log and to
//// a waiting model (`wedge.gleam`). What ends such a kernel is a cell's
//// deadline, which the driver keeps for backgrounded cells too, or the idle
//// limit for a kernel asleep or stopped with nothing bounding it
//// (robot-docs/kernel.md, "Unresponsive kernels").
////
//// A driver is addressed by its pid. Callers send `Request`s on the subject
//// `requests` names, and the driver's own timers and workers send `Tick`s.
//// The last observation it published is in a protected ETS table other
//// processes read without waiting for the driver.

import albedo/kernel/blobs
import albedo/kernel/cell_status.{type CellStatus}
import albedo/kernel/cell_title
import albedo/kernel/environment as child_environment
import albedo/kernel/frame as kernel_frame
import albedo/kernel/launch
import albedo/kernel/link
import albedo/kernel/native
import albedo/kernel/process_probe
import albedo/kernel/python_tree
import albedo/kernel/recovery
import albedo/kernel/restart_log
import albedo/kernel/spare.{type Spare}
import albedo/kernel/supervision.{
  type Proc, type Remote, type Supervised, Remote,
}
import albedo/kernel/wedge
import albedo/kernel/wire
import albedo_bytes/scalars
import albedo_bytes/term
import albedo_bytes/text
import albedo_clock
import albedo_file
import albedo_json
import albedo_process
import albedo_process/local
import albedo_process/registry.{type Registry}
import albedo_protect
import albedo_sdk/kernel.{type Job, Job} as sdk_kernel
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleam/string_tree.{type StringTree}

pub const protocol = 1

/// Bridge, kernel and plugins, end to end. A kernel that exits fails at once
/// (exit status), and the bridge itself fails one that dies before it binds.
/// This only bounds a live one, which a busy machine can slow well past 10 s.
const startup_timeout_ms = 120_000

/// Must exceed the kernel's own cleanup deadline.
const shutdown_grace_ms = 2000

/// A kernel that ignored shutdown gets less patience.
const escalate_term_ms = 200

const escalate_kill_ms = 500

/// A kernel frame is acknowledged within this.
const ack_delay_ms = 100

/// The bridge's exit status when no kernel is there.
const gone_status = 3

/// In the run directory (`albedo_link.SOCKET`).
const socket_name = "kernel.sock"

/// Bytes a unix socket path may take, with its NUL.
const sun_path = 104

/// A remote bridge's exit status when the workspace is no folder.
const no_folder = 4

/// ssh's own.
const ssh_failed = 255

/// Give up waiting for remote job stop confirmation.
const remote_stop_timeout_ms = 15_000

/// Give up waiting for the kernel to answer a job list or read.
const ask_timeout_ms = 10_000

/// A cell claim holds the opening of a turn, so a kernel too slow to answer
/// (native code holding its GIL) leaves the call to the stand-in instead.
const claim_timeout_ms = 1000

const reattach_max_ms = 2000

/// Bytes of kernel.log a failed boot reports.
const log_tail_bytes = 2000

/// Between pings, and the wait for each answer.
const probe_ms = 5000

/// Unanswered pings before the process is judged.
const probe_misses_bound = 3

/// Past a backgrounded cell's deadline before the driver interrupts it.
const backstop_grace_ms = 10_000

/// Past that interrupt before the kernel is ended.
const backstop_kill_ms = 2000

/// The largest packet the driver reads.
const max_frame = 8_388_608

/// A kernel driver, addressed by its pid.
pub type Kernel =
  sdk_kernel.Kernel

pub type Error {
  Unavailable(String)
  Busy
  Lost
  Invalid(String)
  /// The cell outlived its deadline while the kernel was out of reach. It
  /// keeps running there, and its result is journaled when the kernel is
  /// back.
  Detached
}

/// Why a kernel should give way to a current one.
pub type Stale {
  /// It runs another python bundle than the daemon's.
  Bundle
  /// It booted with another module set than its session has now.
  Modules
  /// It speaks another session protocol. Only its frozen frames still work.
  Protocol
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

/// Everything the driver needs to start a kernel (`fresh`) or attach to the
/// one a record names.
pub type Boot {
  Boot(
    owner: Pid,
    python: String,
    bridge: String,
    cwd: String,
    host: fn(String, Dynamic) -> String,
    modules: String,
    link: link.Link,
    run_dir: String,
    kernel: String,
    token: String,
    grace: Int,
    out_seq: Int,
    owned: String,
    /// The session whose kernel this is, named in the restart log.
    session: String,
    fresh: Bool,
    remote: Option(Remote),
    spare: Option(Spare),
  )
}

// ---- state ----

/// How the driver reaches its kernel: a bridge port, or a relay process
/// that speaks as one.
pub type Conn {
  Bridge(Port)
  Relay(Pid)
}

/// The cell someone waits for.
pub type Active {
  Active(
    reply: Subject(Result(String, Error)),
    tag: Reference,
    timer: Timer,
    caller: Monitor,
    id: String,
  )
}

/// A cell the driver sent and the kernel has not answered.
pub type Started {
  Started(
    timeout: Int,
    at: Int,
    summary: String,
    durable: Bool,
    started_at: Int,
    title: String,
  )
}

/// A cell answered as backgrounded, still kept to its deadline here.
pub type Running {
  Running(
    timeout: Int,
    at: Int,
    started_at: Int,
    summary: String,
    title: String,
    durable: Bool,
    synthesized: Bool,
    timer: Reference,
  )
}

pub type StopError {
  JobNotFound
  StopFailed(String)
}

pub type StopWaiter {
  StopWaiter(
    reply: Subject(Result(Nil, StopError)),
    tag: Reference,
    timer: Timer,
    caller: Monitor,
  )
}

pub type Asker {
  Asker(reply: Subject(Result(String, String)), timer: Timer)
}

pub type BackgroundCell {
  BackgroundCell(id: String, command: String, started_at: Int)
}

/// A job the remote plugin reported. It runs over ssh, so it owns no group
/// on this machine and has no pid here.
pub type RemoteJob {
  RemoteJob(
    id: String,
    command: String,
    service: Bool,
    cell: Option(String),
    started: Int,
  )
}

/// The protected table holding the driver's last published facts.
pub type Table

/// Where the driver reads time, arms its timers, and samples its kernel's
/// process. `start` and `detached` use the real ones; a test replaces them
/// to place every tick and verdict itself.
pub type Clock {
  Clock(
    /// Monotonic milliseconds.
    now: fn() -> Int,
    /// Wall-clock milliseconds, for start times shown to people.
    wall: fn() -> Int,
    /// Deliver a tick to this driver after exactly that many milliseconds.
    after: fn(Int, Tick) -> process.Timer,
    /// A local kernel's process, by pid.
    sample: fn(Int) -> process_probe.Sample,
  )
}

/// The clock a running daemon uses.
pub fn real_clock() -> Clock {
  Clock(
    now: albedo_clock.monotonic_ms,
    wall: albedo_clock.system_ms,
    after: fn(milliseconds, tick) {
      process.send_after(ticks(process.self()), milliseconds, tick)
    },
    sample: process_probe.sample,
  )
}

/// One driver's state. Test supports under test/harness build it with
/// `detached` and drive the loop with `serve`.
pub type State {
  State(
    conn: Option(Conn),
    host: fn(String, Dynamic) -> String,
    link: link.Link,
    owner: Pid,
    active: Option(Active),
    events: List(String),
    groups: Dict(String, Proc),
    external: Int,
    awaited_external: Int,
    external_jobs: List(RemoteJob),
    cells: Int,
    target: Option(Proc),
    python: String,
    bridge: String,
    cwd: String,
    remote: Option(Remote),
    spare: Option(Spare),
    modules: String,
    run_dir: String,
    kernel: String,
    token: String,
    table: Option(Table),
    grace: Int,
    in_seq: Int,
    blobs: blobs.Blobs,
    acked: Int,
    kack: Int,
    kdropped: Int,
    out: Int,
    /// The first seq numbered since the kernel last greeted, if any. Those
    /// frames have not been written: the hello says what the kernel has seen,
    /// and they go out then, renumbered past it if a lagging record numbered
    /// them below.
    unsent: Option(Int),
    calls: Dict(String, Bool),
    stopping: Dict(String, List(StopWaiter)),
    asking: Dict(String, Asker),
    hook_scope_epoch: Option(Int),
    /// The bundle the bridge announced, or the relay hashed.
    bundle: Option(String),
    expected_bundle: Option(String),
    /// The bundle the kernel's hello names.
    kernel_bundle: Option(String),
    retries: Int,
    reattach: Option(Reference),
    flush_armed: Bool,
    give_up: Option(Int),
    stale: Option(Stale),
    started: Dict(String, Started),
    running: Dict(String, Running),
    background_cells: List(BackgroundCell),
    probe_armed: Bool,
    probe_seq: Int,
    probe_outstanding: Option(Int),
    probe_misses: Int,
    probe_cpu: wedge.Window,
    unresponsive: Option(wedge.Verdict),
    greeted: Bool,
    hello_by: Int,
    busy: Bool,
    quiescent: Bool,
    bloated: Bool,
    exited: Bool,
    lost: Bool,
    /// The exit status the kernel's port last reported, for the restart log.
    exit_status: Option(Int),
    claims_by: Int,
    /// The session this kernel serves, for the restart log.
    session: String,
    /// When this driver last began serving the kernel, on the monotonic
    /// clock; the restart log's uptime. None before the first hello, and in a
    /// test that drives the loop itself.
    opened_at: Option(Int),
    clock: Clock,
  )
}

/// The least state a driver needs: detached from its kernel, nothing
/// running.
pub fn detached(
  owner: Pid,
  link: link.Link,
  host: fn(String, Dynamic) -> String,
  kernel: String,
) -> State {
  State(
    conn: None,
    host:,
    link:,
    owner:,
    active: None,
    events: [],
    groups: dict.new(),
    external: 0,
    awaited_external: 0,
    external_jobs: [],
    cells: 0,
    target: None,
    python: "",
    bridge: "",
    cwd: "",
    remote: None,
    spare: None,
    modules: "",
    run_dir: "",
    kernel:,
    token: "",
    table: None,
    grace: 0,
    in_seq: 0,
    blobs: blobs.new(),
    acked: 0,
    kack: 0,
    kdropped: 0,
    out: 0,
    unsent: None,
    calls: dict.new(),
    stopping: dict.new(),
    asking: dict.new(),
    hook_scope_epoch: None,
    bundle: None,
    expected_bundle: None,
    kernel_bundle: None,
    retries: 0,
    reattach: None,
    flush_armed: False,
    give_up: None,
    stale: None,
    started: dict.new(),
    running: dict.new(),
    background_cells: [],
    probe_armed: False,
    probe_seq: 0,
    probe_outstanding: None,
    probe_misses: 0,
    probe_cpu: None,
    unresponsive: None,
    greeted: False,
    hello_by: 0,
    busy: False,
    quiescent: False,
    bloated: False,
    exited: False,
    lost: False,
    exit_status: None,
    claims_by: 0,
    session: "",
    opened_at: None,
    clock: real_clock(),
  )
}

// ---- messages ----

/// What callers ask a driver.
pub type Request {
  Execute(
    reply: Subject(Result(String, Error)),
    id: String,
    data: String,
    timeout: Int,
    save: Option(String),
  )
  OsPid(reply: Subject(Result(Int, Nil)))
  JobCount(reply: Subject(Int))
  Observe(reply: Subject(Observation))
  StopJob(reply: Subject(Result(Nil, StopError)), id: String)
  OpenClaims(reply: Subject(Nil))
  Ask(
    reply: Subject(Result(String, String)),
    question: wire.Question,
    within: Within,
  )
  ConfigureHooks(
    reply: Subject(Result(String, String)),
    names: Option(List(String)),
  )
  /// Post an unsolicited event frame. The reply says the frame was persisted
  /// and queued, not that a plugin handled it: handlers report through host
  /// calls of their own.
  Event(
    reply: Subject(Result(Nil, String)),
    id: String,
    name: String,
    payload: json.Json,
  )
  Rebind(reply: Subject(Nil), host: fn(String, Dynamic) -> String)
  Events(reply: Subject(List(String)))
  GetStale(reply: Subject(Option(Stale)))
  MarkStale(reply: Subject(Nil), reason: Stale)
  StopJobs(reply: Subject(Result(List(String), String)))
  Stop(reply: Subject(Result(Nil, String)))
  Detach(reply: Subject(Nil))
  Interrupt
}

/// How long an ask may wait: the deadline the last `open_claims` set, or a
/// budget.
pub type Within {
  Claims
  Within(Int)
}

/// What the driver's timers, workers, and launcher send it.
pub type Tick {
  CellDeadline(Reference)
  CellKill(Reference)
  ProbeTick
  Backstop(id: String, token: Reference)
  BackstopKill(id: String, token: Reference)
  ReattachTimer(Reference)
  HelloTimeout(Conn)
  FlushAck
  HostReply(id: String, reply: String)
  AskTimeout(String)
  StopTimeout(id: String, tag: Reference)
  /// A zygote fork's identity, recorded before adoption can fail.
  LaunchIdentity(fields: Dynamic, reply: Subject(Nil))
}

/// The subject callers address a driver by.
fn requests(kernel: Kernel) -> Subject(Request) {
  process.unsafely_create_subject(
    kernel,
    atom.to_dynamic(atom.create("albedo_kernel")),
  )
}

/// The subject the driver's own timers and workers write to.
pub fn ticks(kernel: Kernel) -> Subject(Tick) {
  process.unsafely_create_subject(
    kernel,
    atom.to_dynamic(atom.create("albedo_kernel_tick")),
  )
}

/// What reaches a driver: the input of one `step`.
pub type Message {
  FromCaller(Request)
  FromTimer(Tick)
  FromKernel(native.Event)
  Down(process.Down)
  Ignored
}

/// What a driver does after one message: go on with this state, or end.
pub type Next {
  Continue(State)
  Halt
}

/// A driver that ended in `ended`, such as `abandon`.
fn halted(_ended: Nil) -> Next {
  Halt
}

/// Owner events in the daemon log, printed as Erlang terms.
type LogEvent {
  KernelUnreachableAtAttach(kernel: String, reason: Trouble)
  KernelBusyAtAttach(kernel: String)
  KernelStartupFailed(kernel: String, error: Error)
  KernelRefusedAttach(reason: Dynamic)
  KernelUnreachable(kernel: String, orphan: Result(Result(Nil, String), Nil))
  BridgeFailed(reason: String)
  KernelSkew(kernel: String, found: Stale, protocol: Dynamic, bundle: Dynamic)
  KernelAnsweringAgain(
    kernel: String,
    verdict: wedge.Verdict,
    detail: ProbeDetail,
  )
  KernelUnresponsive(
    kernel: String,
    verdict: wedge.Verdict,
    detail: ProbeDetail,
  )
  KernelWedged(kernel: String, why: Why, detail: ProbeDetail)
  KernelRestart(kernel: String, cause: Cause)
  JobCleanupFailed(id: String, cleanup: Dynamic)
  KernelCleanupFailed(failures: Dynamic)
  KernelLink(reason: String)
  OwnerLost(String)
  Escalated(String)
  Wedged(String)
  Restart(String)
  StartupReaped(String)
}

type Trouble {
  InvalidHandshake
  Refused
  ExitStatus(Int)
  StartupTimeout
  OutboxUnavailable(String)
  Stopped
}

type Cause {
  MemoryCap
}

/// Why a kernel was ended past what bounded it.
type Why {
  Idle(wedge.Verdict)
  Deadline(String)
}

type ProbeDetail {
  ProbeDetail(
    misses: Int,
    silent_ms: Int,
    cpu_ms: Option(Int),
    cells: Int,
    running: List(String),
  )
}

// ---- callers ----

/// Starts a driver for `boot` and waits until its kernel is ready, reachable
/// later, or failed.
pub fn start(boot: Boot) -> Result(Kernel, Error) {
  let reply = process.new_subject()
  let pid = process.spawn_unlinked(fn() { boot_driver(boot, reply) })
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Lost) })
  let result = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  result
}

fn call(
  kernel: Kernel,
  make: fn(Subject(reply)) -> Request,
) -> Result(reply, Nil) {
  let reply = process.new_subject()
  let monitor = process.monitor(kernel)
  process.send(requests(kernel), make(reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let result = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  result
}

/// `save` is the source to save the cell with the frame that executes it.
pub fn execute(
  kernel: Kernel,
  id: String,
  data: String,
  timeout: Int,
  save: Option(String),
) -> Result(String, Error) {
  case call(kernel, Execute(_, id, data, timeout, save)) {
    Ok(result) -> result
    Error(Nil) -> Error(Lost)
  }
}

/// Last published live cells and jobs. Unknown never means idle.
pub fn live_work(kernel: Kernel) -> Result(Int, Nil) {
  case published(kernel) {
    Ok(facts) -> facts.live_work
    Error(Nil) -> Error(Nil)
  }
}

/// Whether the kernel holds more than its memory cap: the session recycles
/// such a kernel when it rests, even where the pool would keep it resident.
pub fn bloated(kernel: Kernel) -> Bool {
  case published(kernel) {
    Ok(facts) -> facts.bloated
    Error(Nil) -> False
  }
}

/// Background jobs whose groups are still owned, plus running cells. Zero
/// when the kernel cannot answer.
pub fn job_count(kernel: Kernel) -> Int {
  case published(kernel) {
    Ok(facts) -> facts.job_count
    Error(Nil) -> call(kernel, JobCount) |> result.unwrap(0)
  }
}

pub fn stop_job(kernel: Kernel, id: String) -> Result(Nil, StopError) {
  case call(kernel, StopJob(_, id)) {
    Ok(result) -> result
    Error(Nil) -> Error(StopFailed("lost"))
  }
}

/// The kernel's job book as the kernel's own JSON reply.
pub fn job_list(kernel: Kernel) -> Result(String, String) {
  ask(kernel, wire.JobList, Within(ask_timeout_ms))
}

/// One page of a job's output. `offset` is None for the page that ends it.
pub fn job_read(
  kernel: Kernel,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(String, String) {
  ask(kernel, wire.JobRead(job: id, offset:, limit:), Within(ask_timeout_ms))
}

/// Starts the deadline every `cell_claim` until the next call shares, so one
/// recovery waits at most a second however many calls it answers.
pub fn open_claims(kernel: Kernel) -> Nil {
  let _opened = call(kernel, OpenClaims)
  Nil
}

/// A cell whose call a restart lost: the kernel's done frame for it, after
/// backgrounding it if it still runs, as the kernel's own JSON reply.
pub fn cell_claim(kernel: Kernel, id: String) -> Result(String, String) {
  ask(kernel, wire.CellClaim(cell: id), Claims)
}

/// Post an unsolicited `event` frame to the kernel, persisted in its outbox.
pub fn event(
  kernel: Kernel,
  id: String,
  name: String,
  payload: json.Json,
) -> Result(Nil, String) {
  case call(kernel, Event(_, id, name, payload)) {
    Ok(result) -> result
    Error(Nil) -> Error("lost")
  }
}

fn ask(
  kernel: Kernel,
  question: wire.Question,
  within: Within,
) -> Result(String, String) {
  case call(kernel, Ask(_, question, within)) {
    Ok(result) -> result
    Error(Nil) -> Error("lost")
  }
}

/// Drains up to 100 background completion notifications.
pub fn events(kernel: Kernel) -> List(String) {
  call(kernel, Events) |> result.unwrap([])
}

pub fn interrupt(kernel: Kernel) -> Nil {
  process.send(requests(kernel), Interrupt)
}

/// Ends the kernel and every process group it owns. An error names what
/// survived.
pub fn stop(kernel: Kernel) -> Result(Nil, String) {
  case call(kernel, Stop) {
    Ok(result) -> result
    Error(Nil) -> Error("kernel lost before its processes could be supervised")
  }
}

/// Supervises the recorded identities directly, without attaching, staging a
/// bundle, executing a host call, or starting a replacement namespace.
pub fn stop_jobs(kernel: Kernel) -> Result(List(String), String) {
  case call(kernel, StopJobs) {
    Ok(result) -> result
    Error(Nil) -> Error("lost")
  }
}

/// Lets go of the kernel without ending it: the connection closes, the
/// kernel keeps its namespace and jobs, and a later attach picks it up.
pub fn detach(kernel: Kernel) -> Nil {
  let _detached = call(kernel, Detach)
  Nil
}

/// Registers a closure to run when this kernel's job facts change. The
/// driver sees every job frame, so a watching client learns a job started or
/// ended without observing the kernel on a timer. The closure notifies. It
/// never reads the kernel back.
pub fn watch(kernel: Kernel, notify: fn() -> Nil) -> Nil {
  registry.register(watchers(), kernel, notify)
}

/// A kernel handle the session dropped: nothing will publish its facts again.
pub fn unwatch(kernel: Kernel) -> Nil {
  registry.forget(watchers(), kernel)
}

pub fn alive(kernel: Kernel) -> Bool {
  process.is_alive(kernel)
}

/// Whether the kernel was told to end and can no longer serve. A stop that
/// could not confirm every process keeps its driver, owning what survived,
/// so that another stop can finish the job.
/// The kernel's instance id, read from the facts its driver last published:
/// no call, so a wedged or halted driver cannot block a caller that is only
/// naming it in the log.
pub fn instance(kernel: Kernel) -> Option(String) {
  case published(kernel) {
    Ok(facts) -> Some(facts.observation.instance_id)
    Error(Nil) -> None
  }
}

pub fn stopped(kernel: Kernel) -> Bool {
  case published(kernel) {
    Ok(facts) -> facts.exited
    Error(Nil) -> False
  }
}

/// Why the kernel should be swapped, or None while it is current.
pub fn stale(kernel: Kernel) -> Option(Stale) {
  call(kernel, GetStale) |> result.unwrap(None)
}

/// The daemon found a reason the kernel no longer fits.
pub fn mark_stale(kernel: Kernel, reason: Stale) -> Nil {
  let _marked = call(kernel, MarkStale(_, reason))
  Nil
}

/// Last complete observation, even while the driver persists a host call.
pub fn observation(kernel: Kernel) -> Result(Observation, Nil) {
  case published(kernel) {
    Ok(facts) -> Ok(facts.observation)
    Error(Nil) -> {
      let reply = process.new_subject()
      let monitor = process.monitor(kernel)
      process.send(requests(kernel), Observe(reply))
      let selector =
        process.new_selector()
        |> process.select_map(reply, Ok)
        |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
      let result =
        process.selector_receive(selector, 1000) |> result.unwrap(Error(Nil))
      process.demonitor_process(monitor)
      result
    }
  }
}

/// The kernel's own process id, as it declared it. A remote kernel's pid
/// means nothing to this machine.
pub fn os_pid(kernel: Kernel) -> Result(Int, Nil) {
  let found = case published(kernel) {
    Ok(facts) -> facts.os_pid
    Error(Nil) -> call(kernel, OsPid) |> result.unwrap(Error(Nil))
  }
  case found {
    Ok(pid) if pid > 1 -> Ok(pid)
    _ -> Error(Nil)
  }
}

/// Set the inner-call reporting scope on the current attachment.
pub fn configure_hooks(
  kernel: Kernel,
  names: Option(List(String)),
) -> Result(Nil, Error) {
  case call(kernel, ConfigureHooks(_, names)) {
    Ok(Ok(answer)) ->
      case json.parse(answer, decode.at(["ok"], decode.bool)) {
        Ok(True) -> Ok(Nil)
        _ -> Error(Unavailable("kernel hook scope changed during attachment"))
      }
    Ok(Error(reason)) -> Error(Unavailable(reason))
    Error(Nil) -> Error(Lost)
  }
}

/// Swaps the live host RPC closure. A host call already in flight finishes
/// on the closure it captured.
pub fn rebind(
  kernel: Kernel,
  host: fn(String, Dynamic) -> String,
) -> Result(Nil, Error) {
  case call(kernel, Rebind(_, host)) {
    Ok(Nil) -> Ok(Nil)
    Error(Nil) -> Error(Lost)
  }
}

/// Supervises a recorded kernel and its groups directly, then removes its
/// run directory.
pub fn stop_recorded(
  record: link.Record,
  remote: Option(Remote),
) -> Result(Nil, String) {
  let #(target, groups) = supervision.owned(record.owned)
  case target {
    None -> Error("recorded kernel has no verified process identity")
    Some(target) -> {
      let targets = [
        supervision.target_spec("kernel", target),
        ..supervision.job_specs(groups)
      ]
      case
        supervision.verdict(supervision.supervise(
          remote,
          targets,
          supervision.term_ms,
          supervision.kill_ms,
        ))
      {
        Ok(Nil) -> {
          supervision.remove_run_dir(remote, record.run_dir)
          Ok(Nil)
        }
        Error(reason) -> Error(reason)
      }
    }
  }
}

pub fn start_spare(owner: Pid, modules: List(String)) -> Result(Spare, Error) {
  spare.start(owner, modules, cleanup_spare) |> result.map_error(Unavailable)
}

pub fn stop_spare(spare: Spare) -> Result(Nil, String) {
  spare.stop(spare)
}

pub fn spare_current(spare: Spare) -> Bool {
  spare.current(spare)
}

/// Checked signals and process identity, with the kernel's stop authority.
fn cleanup_spare(fields: Dynamic) -> Result(Nil, String) {
  supervision.verdict(supervision.supervise(
    None,
    [supervision.target_spec("spare", supervision.target_of(fields))],
    supervision.term_ms,
    supervision.kill_ms,
  ))
}

// ---- published facts ----

type Published {
  Published(
    observation: Observation,
    os_pid: Result(Int, Nil),
    job_count: Int,
    live_work: Result(Int, Nil),
    bloated: Bool,
    exited: Bool,
  )
}

type Key {
  Facts
}

type TableKey {
  ObservationTable
}

fn table_key() -> local.Key(TableKey, Table) {
  local.key("albedo/kernel/driver", ObservationTable)
}

/// The driver's last published facts, read from its table without asking it.
fn published(kernel: Kernel) -> Result(Published, Nil) {
  case local.peek(kernel, table_key()) {
    Some(table) ->
      case albedo_protect.attempt(fn() { ets_lookup(table, Facts) }) {
        Ok([#(_, facts)]) -> Ok(facts)
        _ -> Error(Nil)
      }
    None -> Error(Nil)
  }
}

fn publish_observation(state: State) -> State {
  case state.table {
    None -> Nil
    Some(table) -> {
      let count = job_count_value(state)
      let _inserted =
        ets_insert(table, #(
          Facts,
          Published(
            observation: observation_value(state),
            os_pid: os_pid_value(state),
            job_count: count,
            live_work: case state.quiescent {
              True -> Ok(count)
              False -> Error(Nil)
            },
            bloated: state.bloated,
            exited: state.exited,
          ),
        ))
      Nil
    }
  }
  state
}

/// Creates the driver's table, which other processes find through its
/// process dictionary.
fn own_table() -> Table {
  let table =
    ets_new(atom.create("albedo_kernel_observation_cache"), [
      atom.create("set"),
      atom.create("protected"),
    ])
  local.put(table_key(), table)
  table
}

fn os_pid_value(state: State) -> Result(Int, Nil) {
  case state.remote, state.target {
    None, Some(supervision.Proc(pid: Some(pid), ..)) -> Ok(pid)
    _, _ -> Error(Nil)
  }
}

fn job_count_value(state: State) -> Int {
  dict.size(state.groups) + state.external + state.cells
}

fn observation_value(state: State) -> Observation {
  let background = background_cells(state)
  let background_ids =
    list.map(background, fn(cell) { cell.id }) |> set.from_list
  let in_background = fn(cell: Option(String)) {
    case cell {
      Some(id) -> set.contains(background_ids, id)
      None -> False
    }
  }
  let child =
    list.count(dict.values(state.groups), fn(group) {
      in_background(group.cell)
    })
    + list.count(state.external_jobs, fn(job) { in_background(job.cell) })
  let count =
    list.length(background)
    + dict.size(state.groups)
    + int.max(list.length(state.external_jobs), state.external)
    - child
  let job_ids =
    dict.keys(state.groups) |> list.sort(string.compare) |> list.take(200)
  let unlisted =
    int.max(
      0,
      state.awaited_external
        - list.count(state.external_jobs, fn(job) { !job.service }),
    )
  Observation(
    instance_id: state.kernel,
    build: state.kernel_bundle,
    linked: option.is_some(state.conn) && state.greeted && !state.busy,
    stale: state.stale,
    live_job_count: count,
    job_ids:,
    running_jobs: job_summaries(background, in_background, state),
    awaited_remote_jobs: unlisted,
    busy: state.busy,
  )
}

/// Backgrounded cells first, then local job groups and remote jobs by id.
fn job_summaries(
  background: List(BackgroundCell),
  in_background: fn(Option(String)) -> Bool,
  state: State,
) -> List(Job) {
  let cells =
    list.map(background, fn(cell) {
      Job(
        cell.id,
        None,
        scalars.take(cell.command, 4096),
        False,
        "cell",
        None,
        cell.started_at,
      )
    })
  let parent = fn(cell: Option(String)) {
    case in_background(cell) {
      True -> cell
      False -> None
    }
  }
  let local =
    dict.to_list(state.groups)
    |> list.map(fn(entry) {
      let #(id, group) = entry
      let pid = case group.pid {
        Some(pid) if pid > 0 -> Some(pid)
        _ -> None
      }
      Job(
        id,
        pid,
        scalars.take(group.command, 4096),
        group.service,
        "command",
        parent(group.cell),
        option.unwrap(group.started, 0),
      )
    })
  let remote =
    list.map(state.external_jobs, fn(job) {
      Job(
        job.id,
        None,
        scalars.take(job.command, 4096),
        job.service,
        "command",
        parent(job.cell),
        job.started,
      )
    })
  let jobs =
    list.append(local, remote)
    |> list.sort(fn(a, b) { string.compare(a.id, b.id) })
  list.append(cells, jobs) |> list.take(100)
}

/// The kernel's backgrounded cells sorted by id, then the cells kept to
/// their deadline here that the kernel did not list.
fn background_cells(state: State) -> List(BackgroundCell) {
  let from_kernel =
    list.sort(state.background_cells, fn(a, b) { string.compare(a.id, b.id) })
  let seen = list.map(from_kernel, fn(cell) { cell.id }) |> set.from_list
  let kept =
    dict.to_list(state.running)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.filter(fn(entry) { !set.contains(seen, entry.0) })
    |> list.map(fn(entry) {
      let #(id, cell) = entry
      BackgroundCell(
        id,
        case cell.title {
          "" -> "python cell"
          title -> title
        },
        cell.started_at,
      )
    })
  list.append(from_kernel, kept)
}

/// A watching session publishes the kernel's facts, so it is told here
/// rather than observing on a timer. Comparing the facts keeps a frame that
/// changed nothing about them from waking it.
fn notice(before: State, after: State) -> State {
  use <- bool.guard(when: facts(before) == facts(after), return: after)
  let published = publish_observation(after)
  registry.call(watchers(), process.self(), missing: Nil, crashed: Nil)
  published
}

fn facts(state: State) -> Dynamic {
  to_dynamic(#(
    #(option.is_some(state.conn), state.greeted),
    state.kernel_bundle,
    state.stale,
    state.groups,
    #(state.external, state.awaited_external, state.external_jobs, state.cells),
    state.background_cells,
    dict.keys(state.running) |> list.sort(string.compare),
    #(state.quiescent, state.bloated, state.target, state.busy, state.exited),
  ))
}

// ---- startup ----

type Mode {
  StartMode
  AttachMode
}

fn boot_driver(boot: Boot, reply: Subject(Result(Kernel, Error))) -> Nil {
  albedo_process.label(atom.create("albedo_kernel"), boot.kernel)
  process.trap_exits(True)
  let _monitor = process.monitor(boot.owner)
  // What the record says the kernel owned, so a kernel found dead at this
  // attach still has its groups ended.
  let #(target, groups) = supervision.owned(boot.owned)
  let state =
    State(
      ..detached(boot.owner, boot.link, boot.host, boot.kernel),
      groups:,
      target:,
      python: boot.python,
      bridge: boot.bridge,
      cwd: boot.cwd,
      remote: boot.remote,
      spare: boot.spare,
      modules: boot.modules,
      run_dir: boot.run_dir,
      token: boot.token,
      session: boot.session,
      table: Some(own_table()),
      grace: boot.grace,
      out: boot.out_seq,
      // An attach may use any compatible staged bridge. Compare the kernel
      // with the daemon's build even when the current bundle is not staged.
      expected_bundle: case boot.remote, boot.fresh {
        Some(_), False -> python_tree.digest(albedo_file.dirname(boot.bridge))
        _, _ -> None
      },
    )
  let mode = case boot.fresh {
    True -> StartMode
    False -> AttachMode
  }
  case open_bridge(state, mode) {
    Ok(opened) ->
      startup(opened, mode, reply, state.clock.now() + startup_timeout_ms)
    Error(reason) -> process.send(reply, Error(Unavailable(reason)))
  }
}

/// A bridge that starts the kernel, or one that attaches to the running
/// one. The attach frame goes first either way: the token, what we have
/// seen, and how long the kernel may outlive a dropped connection. A remote
/// kernel's bridge is the same argv run over ssh, so a dropped ssh
/// connection is just a bridge that exited. A local kernel gets a relay.
fn open_bridge(state: State, mode: Mode) -> Result(State, String) {
  let socket_fits =
    string.code_unit_size(state.run_dir)
    + string.code_unit_size("/" <> socket_name)
    < sun_path
  case state.remote {
    None if socket_fits -> open_relay(state, mode)
    _ -> open_bridge_port(state, mode)
  }
}

fn open_bridge_port(state: State, mode: Mode) -> Result(State, String) {
  let #(args, cd) = case mode {
    StartMode -> #(["start", state.run_dir, state.modules], state.cwd)
    AttachMode -> #(["attach", state.run_dir], "/")
  }
  // A remote bridge's command line is fixed (albedo_ssh.py builds and
  // quotes it). Its arguments and folder go as the first frame instead.
  let #(executable, argv, directory, environment, first) = case state.remote {
    None -> #(
      native.python(state.python, "bridge"),
      ["-u", state.bridge, ..args],
      cd,
      child_environment.clean(),
      [],
    )
    Some(Remote(commands, _)) -> {
      let spec = case mode {
        StartMode -> [
          #("argv", json.array(args, json.string)),
          #("cwd", json.string(cd)),
        ]
        AttachMode -> [#("argv", json.array(args, json.string))]
      }
      let #(ssh, ssh_args, ssh_environment) =
        supervision.ssh_command(commands, commands.bridge)
      #(ssh, ssh_args, "/", ssh_environment, [
        json.object([#("bridge", json.object(spec))]) |> json.to_string,
      ])
    }
  }
  native.open(executable, [
    native.Binary,
    native.Packet(4),
    native.UseStdio,
    native.ExitStatus,
    native.Hide,
    native.Args(argv),
    native.Cd(directory),
    native.Env(environment),
  ])
  |> result.map(fn(port) { handshake(state, Bridge(port), first) })
}

/// The relay announces nothing, so the bundle a bridge would have announced
/// is read here, from the tree the kernel starts from.
fn open_relay(state: State, mode: Mode) -> Result(State, String) {
  use cold <- result.try(case mode {
    StartMode -> {
      use _ <- result.try(ensure_run_dir(state.run_dir))
      Ok(
        Some(launch.Cold(
          state.python,
          [
            "-u",
            albedo_file.join(
              albedo_file.dirname(state.bridge),
              "albedo_kernel.py",
            ),
            "--run",
            state.run_dir,
            state.modules,
          ],
          state.cwd,
          state.token,
        )),
      )
    }
    AttachMode -> Ok(None)
  })
  let socket = state.run_dir <> "/" <> socket_name
  let owner = process.self()
  let spec = spare.Spec(state.cwd, state.run_dir, state.modules, state.token)
  let fallback = !python_tree.primary(state.bridge)
  let chosen = state.spare
  let kernel = state.kernel
  let relay =
    process.spawn_unlinked(fn() {
      albedo_process.label(atom.create("albedo_relay"), kernel)
      launch.relay(owner, socket, fn() {
        case cold {
          None -> 0
          Some(cold) -> warm_launch(fallback, chosen, spec, cold, owner)
        }
      })
    })
  Ok(
    handshake(
      State(
        ..state,
        bundle: python_tree.digest(albedo_file.dirname(state.bridge)),
      ),
      Relay(relay),
      [],
    ),
  )
}

fn warm_launch(
  fallback: Bool,
  chosen: Option(Spare),
  spec: spare.Spec,
  cold: launch.Cold,
  owner: Pid,
) -> Int {
  launch.start(
    fallback,
    chosen,
    fn() {
      spare.fork(spec, cleanup_spare, fn(fields) {
        remember_launch(owner, fields)
      })
    },
    fn(chosen) { spare.adopt(chosen, spec) },
    fn() { launch.cold(cold) },
  )
}

/// The driver records a direct fork before adoption can fail. A failed
/// launch then uses the existing checked cleanup and durable reconciliation.
fn remember_launch(owner: Pid, fields: Dynamic) -> Result(Nil, Nil) {
  let monitor = process.monitor(owner)
  let reply = process.new_subject()
  process.send(ticks(owner), LaunchIdentity(fields, reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let result = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  result
}

/// The kernel chdirs into its run directory before anything else, so the
/// daemon makes it rather than trusting the entry script to: a replaced or
/// older entry script skips that step.
fn ensure_run_dir(run_dir: String) -> Result(Nil, String) {
  case albedo_file.make_parent(albedo_file.join(run_dir, "x")) {
    Ok(Nil) -> {
      let _chmod = albedo_file.change_mode(run_dir, 0o700)
      Ok(Nil)
    }
    Error(err) ->
      Error(
        "kernel run directory could not be made: " <> atom.to_string(err.reason),
      )
  }
}

fn handshake(state: State, conn: Conn, first: List(String)) -> State {
  let attach =
    json.object([
      #(
        "attach",
        json.object([
          #("kernel", json.string(state.kernel)),
          #("token", json.string(state.token)),
          #("ack", json.int(state.in_seq)),
          #("grace", json.int(state.grace)),
        ]),
      ),
    ])
    |> json.to_string
  list.each(list.append(first, [attach]), fn(frame) {
    conn_send(conn, bytes_tree.from_string(frame))
  })
  State(
    ..state,
    conn: Some(conn),
    acked: state.in_seq,
    greeted: False,
    hello_by: state.clock.now() + albedo_clock.delay_ms(reattach_max_ms),
  )
}

/// A fresh local kernel that reached ready on the bundle its relay hashed
/// has its tree saved for fallback boots.
fn keep_good(state: State) -> Nil {
  case state.remote, state.bundle, state.kernel_bundle {
    None, Some(bundle), Some(declared) if bundle == declared ->
      python_tree.keep(state.bridge, bundle)
    _, _, _ -> Nil
  }
}

type Startup {
  StartTick(Tick)
  StartKernel(native.Event)
  StartDown
}

/// Plugin setup can call the host or start a job before the ready
/// handshake. Admission and ownership stay responsive through the same
/// absolute boot deadline.
fn startup(
  state: State,
  mode: Mode,
  reply: Subject(Result(Kernel, Error)),
  deadline: Int,
) -> Nil {
  let after =
    int.max(1, hello_deadline(state, mode, deadline) - state.clock.now())
  let selector =
    process.new_selector()
    |> process.select_map(ticks(process.self()), StartTick)
    |> select_conn(state.conn, StartKernel)
    |> process.select_monitors(fn(_) { StartDown })
  let attach = mode == AttachMode
  let remote = option.is_some(state.remote)
  case process.selector_receive(selector, after) {
    Ok(StartTick(LaunchIdentity(fields, identity))) -> {
      let target = supervision.target_of(fields)
      link_record(state, identity_fields(target, None))
      process.send(identity, Nil)
      startup(State(..state, target: Some(target)), mode, reply, deadline)
    }
    Ok(StartTick(HostReply(id, answer))) ->
      startup(host_reply(id, answer, state), mode, reply, deadline)
    Ok(StartTick(FlushAck)) -> startup(flush_ack(state), mode, reply, deadline)
    Ok(StartTick(_)) -> startup(state, mode, reply, deadline)
    Ok(StartKernel(native.Data(data))) ->
      startup_data(data, state, mode, attach, reply, deadline)
    Ok(StartKernel(native.Eol(_))) | Ok(StartKernel(native.NoEol(_))) ->
      bad_handshake(state, attach, reply)
    Ok(StartKernel(native.Exited(status))) ->
      startup_exited(state, status, attach, remote, reply)
    Ok(StartKernel(_)) -> startup(state, mode, reply, deadline)
    Ok(StartDown) -> startup_down(state, attach, reply)
    Error(Nil) -> startup_timeout(state, mode, remote, reply)
  }
}

fn startup_data(
  data: BitArray,
  state: State,
  mode: Mode,
  attach: Bool,
  reply: Subject(Result(Kernel, Error)),
  deadline: Int,
) -> Nil {
  case bit_array.byte_size(data) <= max_frame {
    True -> startup_frame(data, state, mode, reply, deadline)
    False -> bad_handshake(state, attach, reply)
  }
}

fn startup_exited(
  state: State,
  status: Int,
  attach: Bool,
  remote: Bool,
  reply: Subject(Result(Kernel, Error)),
) -> Nil {
  let state = State(..state, conn: None, exit_status: Some(status))
  case attach, status == gone_status, remote {
    True, True, _ ->
      case gone(state) {
        True -> startup_fail(state, reply, Lost)
        False -> unreachable(state, reply, Refused)
      }
    // Only "no kernel there" or a refusal proves a recorded kernel gone.
    // Any other end of an attach (ssh down, a socket that refuses us for
    // another reason, a timeout) is a connection that dropped: the
    // kernel stays ours and is attached again in the background.
    True, False, _ -> unreachable(state, reply, ExitStatus(status))
    False, _, True if status == no_folder ->
      startup_fail(
        state,
        reply,
        Unavailable(state.cwd <> " is not a folder there"),
      )
    False, _, True if status == ssh_failed ->
      startup_fail(state, reply, Unavailable("ssh to the kernel's host failed"))
    False, _, _ ->
      startup_fail(state, reply, Unavailable("python exited at startup"))
  }
}

fn startup_down(
  state: State,
  attach: Bool,
  reply: Subject(Result(Kernel, Error)),
) -> Nil {
  case attach {
    True -> {
      // The daemon is stopping: let the kernel be, as a detach would.
      conn_close(state.conn)
      process.send(
        reply,
        Error(Unavailable("kernel owner stopped during attach")),
      )
    }
    False -> startup_fail(state, reply, Lost)
  }
}

fn startup_timeout(
  state: State,
  mode: Mode,
  remote: Bool,
  reply: Subject(Result(Kernel, Error)),
) -> Nil {
  case mode {
    AttachMode if !state.greeted && !remote -> no_hello_at_attach(state, reply)
    AttachMode -> unreachable(state, reply, StartupTimeout)
    StartMode ->
      startup_fail(state, reply, Unavailable("python startup timed out"))
  }
}

fn bad_handshake(
  state: State,
  attach: Bool,
  reply: Subject(Result(Kernel, Error)),
) -> Nil {
  case attach {
    True -> unreachable(state, reply, InvalidHandshake)
    False -> startup_fail(state, reply, Unavailable("invalid kernel handshake"))
  }
}

fn startup_frame(
  data: BitArray,
  state: State,
  mode: Mode,
  reply: Subject(Result(Kernel, Error)),
  deadline: Int,
) -> Nil {
  case read_wire(data, state) {
    WFrame(frame, next) ->
      startup_wire_frame(frame, next, mode, reply, deadline)
    WHello(greeting, next) ->
      startup_hello(greeting, next, mode, reply, deadline)
    WRefused(_, next) -> startup_fail(next, reply, Lost)
    WSkip(next) | WPong(_, next) -> startup(next, mode, reply, deadline)
    WInvalid -> bad_handshake(state, mode == AttachMode, reply)
  }
}

fn startup_wire_frame(
  frame: kernel_frame.Frame,
  next: State,
  mode: Mode,
  reply: Subject(Result(Kernel, Error)),
  deadline: Int,
) -> Nil {
  case frame.kind {
    kernel_frame.Ready -> startup_ready(frame, next, mode, reply)
    kernel_frame.StartupError ->
      case decode.run(frame.body, decode.at(["message"], decode.string)) {
        Ok(message) -> startup_fail(next, reply, Unavailable(message))
        Error(_) -> startup(handle_frame(frame, next), mode, reply, deadline)
      }
    _ -> startup(handle_frame(frame, next), mode, reply, deadline)
  }
}

fn startup_hello(
  greeting: Dynamic,
  next: State,
  mode: Mode,
  reply: Subject(Result(Kernel, Error)),
  deadline: Int,
) -> Nil {
  case hello(greeting, next) {
    Ok(greeted) -> {
      let ready =
        decode.run(greeting, decode.at(["ready"], decode.bool)) == Ok(True)
      case ready && mode == AttachMode {
        True -> started(greeted, reply)
        False -> startup(greeted, mode, reply, deadline)
      }
    }
    Error(#(reason, kept)) ->
      case mode {
        AttachMode -> unreachable(kept, reply, OutboxUnavailable(reason))
        StartMode -> startup_fail(kept, reply, Unavailable(reason))
      }
  }
}

fn out_of_step(stale: Stale) -> String {
  case stale {
    Protocol ->
      "the python kernel speaks another protocol than this daemon: albedo's python bundle and daemon are out of step; reinstall or rebuild albedo"
    _ ->
      "the python kernel reports another bundle than its bridge: albedo's python files changed while it booted, or are out of step; try again"
  }
}

fn started(state: State, reply: Subject(Result(Kernel, Error))) -> Nil {
  let state =
    publish_observation(State(..state, opened_at: Some(state.clock.now())))
  process.send(reply, Ok(process.self()))
  serve(state)
}

/// A kernel on record that did not answer this attach and was not proved
/// gone: the session gets it at once, reattaching, and the attach goes on in
/// the background.
fn unreachable(
  state: State,
  reply: Subject(Result(Kernel, Error)),
  reason: Trouble,
) -> Nil {
  conn_close(state.conn)
  native.log(KernelUnreachableAtAttach(state.kernel, reason))
  started(lost_at(reattach_later(State(..state, conn: None))), reply)
}

/// A local kernel that accepted the attach but sent no hello: one whose
/// process is gone is gone, a stopped one is unreachable, and a busy one is
/// handed to the session as is, its hello still awaited on this connection.
fn no_hello_at_attach(
  state: State,
  reply: Subject(Result(Kernel, Error)),
) -> Nil {
  case recovery.no_hello(held_up(state)) {
    recovery.ConfirmLoss -> startup_fail(state, reply, Lost)
    recovery.RetryConnection -> unreachable(state, reply, Stopped)
    recovery.AwaitHello -> {
      native.log(KernelBusyAtAttach(state.kernel))
      started(await_hello(State(..state, busy: True)), reply)
    }
  }
}

fn startup_fail(
  state: State,
  reply: Subject(Result(Kernel, Error)),
  error: Error,
) -> Nil {
  let reported = with_log_tail(state, error)
  native.log(KernelStartupFailed(state.kernel, reported))
  // A failed boot is a start that never served. A kernel found gone is a stop
  // of the recorded kernel instead, and `record_lost` (in `reap_start`) logs
  // that one, with the status or signal it can see.
  case error {
    Lost -> Nil
    _ ->
      note_stop(
        state,
        None,
        restart_log.cause_of_death(state.exit_status, death_note(state)),
      )
  }
  reap_start(State(..state, lost: error == Lost))
  process.send(reply, Error(reported))
}

/// A local kernel's stderr goes to kernel.log until its own capture starts,
/// so a traceback at startup is there and nowhere else.
fn read_log(state: State) -> Result(String, Nil) {
  case state.remote {
    Some(_) -> Error(Nil)
    None ->
      case albedo_file.read(albedo_file.join(state.run_dir, "kernel.log")) {
        Ok(log) if log != <<>> -> Ok(log_tail(log))
        _ -> Error(Nil)
      }
  }
}

fn with_log_tail(state: State, error: Error) -> Error {
  case error {
    Unavailable(message) ->
      case read_log(state) {
        Ok(tail) -> Unavailable(message <> ": " <> tail)
        Error(Nil) -> error
      }
    _ -> error
  }
}

/// The line of kernel.log that says why the kernel died, when it says.
fn death_note(state: State) -> Option(String) {
  case read_log(state) {
    Error(Nil) -> None
    Ok(tail) -> {
      let lines =
        lines(tail) |> list.map(string.trim) |> list.filter(fn(l) { l != "" })
      let fatal =
        list.filter(lines, fn(line) {
          string.contains(line, "Fatal Python error:")
          || string.contains(line, "received SIG")
        })
      case list.last(fatal), list.last(lines) {
        Ok(line), _ | Error(Nil), Ok(line) -> Some(scalars.take(line, 200))
        Error(Nil), Error(Nil) -> None
      }
    }
  }
}

/// Lines split at `\n`. Callers trim them, which drops a `\r` too.
fn lines(text: String) -> List(String) {
  string.split(text, "\n")
}

/// The last lines of the log that fit in the tail's bytes, as valid text.
fn log_tail(log: BitArray) -> String {
  let size = bit_array.byte_size(log)
  let tail = case size > log_tail_bytes {
    True -> {
      let cut =
        bit_array.slice(log, size - log_tail_bytes, log_tail_bytes)
        |> result.unwrap(<<>>)
      case split_once(cut, <<"\n">>) {
        [_, rest] -> rest
        _ -> cut
      }
    }
    False -> log
  }
  case bit_array.to_string(tail) {
    Ok(text) -> string.trim(text)
    Error(Nil) -> "(kernel.log is not text)"
  }
}

// ---- the loop ----

/// Runs the driver loop in the calling process. Test supports start a
/// driver this way with a hand-built state.
pub fn serve(state: State) -> Nil {
  case state.table {
    Some(_) -> loop(state)
    None -> loop(State(..state, table: Some(own_table())))
  }
}

fn select_conn(
  selector: process.Selector(message),
  conn: Option(Conn),
  mapping: fn(native.Event) -> message,
) -> process.Selector(message) {
  case conn {
    Some(conn) -> native.select(selector, conn_dynamic(conn), mapping)
    None -> selector
  }
}

fn loop(state: State) -> Nil {
  let state = arm_probe(state)
  let selector =
    process.new_selector()
    |> process.select_map(requests(process.self()), FromCaller)
    |> process.select_map(ticks(process.self()), FromTimer)
    |> select_conn(state.conn, FromKernel)
    |> process.select_monitors(Down)
    |> process.select_other(fn(_) { Ignored })
  case process.selector_receive(selector, albedo_clock.delay_ms(100)) {
    Ok(message) ->
      case step(state, message) {
        Continue(state) -> loop(state)
        Halt -> Nil
      }
    Error(Nil) -> {
      // Drop frame decoding and host-call garbage after a quiet burst.
      let _hibernated = native.hibernate()
      loop(state)
    }
  }
}

/// Handle one message, as the driver's loop does, and say what comes next.
/// The loop arms the liveness probe before it waits; a test that steps the
/// driver itself calls `arm_probe` where the loop would.
pub fn step(state: State, message: Message) -> Next {
  case message {
    FromCaller(request) -> requested(request, state)
    FromTimer(tick) -> ticked(tick, state)
    FromKernel(event) -> kernel_event(event, state)
    Down(down) -> caller_down(down, state)
    Ignored -> Continue(state)
  }
}

fn requested(request: Request, state: State) -> Next {
  case request {
    Execute(reply, id, data, timeout, save) ->
      execute_cell(reply, id, data, timeout, save, state)
    OsPid(reply) -> {
      process.send(reply, os_pid_value(state))
      Continue(state)
    }
    JobCount(reply) -> {
      process.send(reply, job_count_value(state))
      Continue(state)
    }
    Observe(reply) -> {
      process.send(reply, observation_value(state))
      Continue(state)
    }
    StopJob(reply, id) -> stop_one_job(reply, id, state)
    Event(reply, id, name, payload) ->
      queue_event(reply, id, name, payload, state)
    OpenClaims(reply) -> {
      process.send(reply, Nil)
      Continue(State(..state, claims_by: state.clock.now() + claim_timeout_ms))
    }
    Ask(reply, question, within) -> ask_kernel(reply, question, within, state)
    ConfigureHooks(reply, names) -> configure_kernel_hooks(reply, names, state)
    Rebind(reply, host) -> {
      process.send(reply, Nil)
      Continue(State(..state, host:))
    }
    Events(reply) -> {
      process.send(reply, list.reverse(state.events))
      Continue(State(..state, events: []))
    }
    GetStale(reply) -> {
      process.send(reply, state.stale)
      Continue(state)
    }
    MarkStale(reply, reason) -> {
      let next = mark_driver_stale(state, reason)
      process.send(reply, Nil)
      Continue(next)
    }
    StopJobs(reply) -> stop_kernel_jobs(reply, state)
    Stop(reply) -> stop_kernel(reply, state)
    Detach(reply) -> {
      conn_close(state.conn)
      process.send(reply, Nil)
      Halt
    }
    Interrupt -> Continue(interrupt_active(state, wire.Cancelled))
  }
}

fn mark_driver_stale(state: State, reason: Stale) -> State {
  case state.stale {
    None -> publish_observation(State(..state, stale: Some(reason)))
    Some(_) -> state
  }
}

fn queue_event(
  reply: Subject(Result(Nil, String)),
  id: String,
  name: String,
  payload: json.Json,
  state: State,
) -> Next {
  // Unlike an ask, an event is worth persisting while the kernel is
  // unreachable: deliver() holds it until the hello, and the outbox
  // resends it after a reattach.
  case send(wire.Event(id:, name:, payload:), state) {
    Ok(sent) -> {
      process.send(reply, Ok(Nil))
      Continue(sent)
    }
    Error(#(reason, kept)) -> {
      process.send(reply, Error(persistence_error(reason)))
      Continue(kept)
    }
  }
}

fn ask_kernel(
  reply: Subject(Result(String, String)),
  question: wire.Question,
  within: Within,
  state: State,
) -> Next {
  case within {
    _ if state.conn == None -> {
      process.send(reply, Error("kernel is unreachable"))
      Continue(state)
    }
    Claims -> {
      case recovery.claim_wait(state.claims_by, state.clock.now()) {
        Ok(left) ->
          process.send(
            requests(process.self()),
            Ask(reply, question, Within(left)),
          )
        Error(Nil) ->
          process.send(reply, Error("the recovery's claim deadline passed"))
      }
      Continue(state)
    }
    Within(timeout) -> {
      // The caller is not monitored: a dead caller only costs a reply
      // nobody reads.
      let rid = "ask-" <> int.to_string(native.unique())
      case send(wire.Ask(id: rid, question:), state) {
        Ok(sent) -> {
          let timer =
            state.clock.after(albedo_clock.delay_ms(timeout), AskTimeout(rid))
          Continue(
            State(
              ..sent,
              asking: dict.insert(sent.asking, rid, Asker(reply, timer)),
            ),
          )
        }
        Error(#(reason, kept)) -> {
          process.send(reply, Error(persistence_error(reason)))
          Continue(kept)
        }
      }
    }
  }
}

fn configure_kernel_hooks(
  reply: Subject(Result(String, String)),
  names: Option(List(String)),
  state: State,
) -> Next {
  case state.hook_scope_epoch {
    None -> {
      // Older kernels always send every hook report.
      process.send(reply, Ok("{\"ok\":true}"))
      Continue(state)
    }
    Some(epoch) ->
      requested(
        Ask(reply, wire.HookScope(epoch, names), Within(ask_timeout_ms)),
        state,
      )
  }
}

fn stop_kernel_jobs(
  reply: Subject(Result(List(String), String)),
  state: State,
) -> Next {
  case shutdown_state(state, supervision.term_ms, supervision.kill_ms) {
    #(Ok(Nil), _, jobs) -> {
      process.send(
        reply,
        Ok(dict.keys(jobs) |> list.sort(string.compare) |> list.take(200)),
      )
      Halt
    }
    #(Error(reason), retained, _) -> {
      let next = notice(state, retained)
      process.send(reply, Error(reason))
      Continue(next)
    }
  }
}

fn stop_kernel(reply: Subject(Result(Nil, String)), state: State) -> Next {
  case shutdown_state(state, supervision.term_ms, supervision.kill_ms) {
    #(Ok(Nil), _, _) -> {
      process.send(reply, Ok(Nil))
      Halt
    }
    #(Error(reason), retained, _) -> {
      let next = notice(state, retained)
      process.send(reply, Error(reason))
      Continue(next)
    }
  }
}

fn stop_one_job(
  reply: Subject(Result(Nil, StopError)),
  id: String,
  state: State,
) -> Next {
  case dict.get(state.groups, id) {
    Ok(group) -> {
      let answer =
        supervision.verdict(supervision.supervise(
          state.remote,
          [supervision.target_spec("job " <> id, group)],
          supervision.term_ms,
          supervision.kill_ms,
        ))
      process.send(reply, result.map_error(answer, StopFailed))
      Continue(state)
    }
    Error(Nil) -> {
      let known =
        list.append(
          list.map(state.external_jobs, fn(job) { job.id }),
          list.map(background_cells(state), fn(cell) { cell.id }),
        )
      case list.contains(known, id), state.conn {
        False, _ -> {
          process.send(reply, Error(JobNotFound))
          Continue(state)
        }
        True, None -> {
          process.send(reply, Error(StopFailed("kernel is unreachable")))
          Continue(state)
        }
        True, Some(_) -> stop_remote_job(reply, id, state)
      }
    }
  }
}

fn startup_ready(
  frame: kernel_frame.Frame,
  next: State,
  mode: Mode,
  reply: Subject(Result(Kernel, Error)),
) -> Nil {
  let next = State(..next, target: Some(supervision.target_of(frame.body)))
  case mode, next.stale {
    // A kernel booted now from the current bundle can only be stale
    // when this daemon and that bundle disagree: swapping it would
    // boot another just like it, forever.
    StartMode, Some(stale) ->
      startup_fail(next, reply, Unavailable(out_of_step(stale)))
    StartMode, None -> {
      keep_good(next)
      started(next, reply)
    }
    AttachMode, _ -> started(next, reply)
  }
}

fn execute_cell(
  reply: Subject(Result(String, Error)),
  id: String,
  data: String,
  timeout: Int,
  save: Option(String),
  state: State,
) -> Next {
  case state.active {
    Some(_) -> {
      process.send(reply, Error(Busy))
      Continue(state)
    }
    None -> {
      let cell = option.map(save, fn(source) { #(id, source) })
      case send_encoded(data, state, cell) {
        Ok(sent) -> {
          let tag = reference.new()
          let timer =
            state.clock.after(albedo_clock.delay_ms(timeout), CellDeadline(tag))
          let caller = monitor_subject(reply)
          let sent =
            State(..sent, active: Some(Active(reply, tag, timer, caller, id)))
          Continue(starting(id, data, timeout, sent))
        }
        Error(#(reason, kept)) -> {
          process.send(reply, Error(Unavailable(persistence_error(reason))))
          Continue(kept)
        }
      }
    }
  }
}

fn stop_remote_job(
  reply: Subject(Result(Nil, StopError)),
  id: String,
  state: State,
) -> Next {
  case send(wire.JobStop(id:), state) {
    Ok(sent) -> {
      let tag = reference.new()
      let timer =
        state.clock.after(
          albedo_clock.delay_ms(remote_stop_timeout_ms),
          StopTimeout(id, tag),
        )
      let waiter = StopWaiter(reply, tag, timer, monitor_subject(reply))
      let waiters = dict.get(sent.stopping, id) |> result.unwrap([])
      Continue(
        State(
          ..sent,
          stopping: dict.insert(sent.stopping, id, [waiter, ..waiters]),
        ),
      )
    }
    Error(#(reason, kept)) -> {
      process.send(reply, Error(StopFailed(persistence_error(reason))))
      Continue(kept)
    }
  }
}

fn ticked(tick: Tick, state: State) -> Next {
  let unreachable_now = state.conn == None || state.busy
  case tick {
    CellDeadline(tag) -> tick_cell_deadline(tag, unreachable_now, state)
    CellKill(tag) -> tick_cell_kill(tag, unreachable_now, state)
    ProbeTick -> tick_probe(state)
    Backstop(id, token) -> Continue(backstop(id, token, state))
    BackstopKill(id, token) -> tick_backstop_kill(id, token, state)
    ReattachTimer(token) -> tick_reattach(token, state)
    HelloTimeout(conn) -> tick_hello_timeout(conn, state)
    FlushAck -> Continue(flush_ack(state))
    HostReply(id, answer) -> Continue(host_reply(id, answer, state))
    AskTimeout(rid) -> tick_ask_timeout(rid, state)
    StopTimeout(id, tag) -> handle_stop_timeout(id, tag, state)
    // A launch that reports after startup has nobody to record it.
    LaunchIdentity(_, _) -> Continue(state)
  }
}

fn tick_cell_deadline(
  tag: Reference,
  unreachable_now: Bool,
  state: State,
) -> Next {
  case state.active {
    Some(active) if active.tag == tag && unreachable_now ->
      // Nobody can hear the cell right now. It keeps running. The
      // interrupt waits in the outbox (or the busy kernel's socket) and
      // its result is journaled when it arrives.
      Continue(answer_detached(interrupt_active(state, wire.Deadline)))
    Some(active) if active.tag == tag ->
      Continue(interrupt_active(state, wire.Deadline))
    _ -> Continue(state)
  }
}

fn tick_cell_kill(tag: Reference, unreachable_now: Bool, state: State) -> Next {
  case state.active {
    Some(active) if active.tag == tag && unreachable_now ->
      Continue(answer_detached(state))
    // The kernel could not even answer a probe: the caller is told why,
    // and what to expect, rather than that the kernel is lost.
    Some(active) if active.tag == tag && state.unresponsive != None ->
      halted(wedged(Deadline(active.id), state))
    Some(active) if active.tag == tag -> {
      // A forced stop loses the execution. Its groups are supervised
      // before the caller is answered, so the kernel is gone by then.
      process.demonitor_process(active.caller)
      // The cell outlived its deadline and could not be interrupted: the
      // kernel goes with it, killed rather than shut down.
      note_stop(state, None, restart_log.Unresponsive)
      report(Escalated, shutdown(state, escalate_term_ms, escalate_kill_ms))
      process.send(active.reply, Error(Lost))
      Halt
    }
    _ -> Continue(state)
  }
}

fn tick_probe(state: State) -> Next {
  case probe_tick(State(..state, probe_armed: False)) {
    Over -> Halt
    Continued(next) -> Continue(notice(state, next))
  }
}

fn tick_backstop_kill(id: String, token: Reference, state: State) -> Next {
  case dict.get(state.running, id) {
    Ok(cell) if cell.timer == token -> halted(wedged(Deadline(id), state))
    // It ended between the interrupt and now, or went to the background
    // again since: nothing to do.
    _ -> Continue(state)
  }
}

fn tick_reattach(token: Reference, state: State) -> Next {
  use <- bool.guard(
    !recovery.accepts_timer(
      recovery.ReattachTimer(state.reattach, state.conn != None),
      token,
    ),
    Continue(state),
  )
  reattach(State(..state, reattach: None))
}

fn tick_hello_timeout(conn: Conn, state: State) -> Next {
  use <- bool.guard(state.conn != Some(conn) || state.greeted, Continue(state))
  no_hello(state)
}

fn tick_ask_timeout(rid: String, state: State) -> Next {
  case dict.get(state.asking, rid) {
    Error(Nil) -> Continue(state)
    Ok(asker) -> {
      process.send(asker.reply, Error("the kernel did not answer in time"))
      Continue(State(..state, asking: dict.delete(state.asking, rid)))
    }
  }
}

fn handle_stop_timeout(id: String, tag: Reference, state: State) -> Next {
  let waiters = dict.get(state.stopping, id) |> result.unwrap([])
  case list.partition(waiters, fn(waiter) { waiter.tag == tag }) {
    #([waiter], remaining) -> {
      process.demonitor_process(waiter.caller)
      process.send(
        waiter.reply,
        Error(StopFailed(
          "Albedo could not confirm that the remote job stopped within 15 seconds. It may still be running. Check the job before starting the work again.",
        )),
      )
      let stopping = case remaining {
        [] -> dict.delete(state.stopping, id)
        _ -> dict.insert(state.stopping, id, remaining)
      }
      Continue(State(..state, stopping:))
    }
    _ -> Continue(state)
  }
}

fn kernel_event(event: native.Event, state: State) -> Next {
  case event {
    native.Data(data) ->
      case bit_array.byte_size(data) <= max_frame {
        False -> halted(abandon(state))
        True -> handle_wire_data(data, state)
      }
    native.Eol(_) | native.NoEol(_) -> halted(abandon(state))
    native.Exited(status) ->
      bridge_lost(
        State(..state, exit_status: Some(status)),
        status == gone_status,
      )
    native.Closed | native.Other(_) -> Continue(state)
  }
}

fn handle_wire_data(data: BitArray, state: State) -> Next {
  case read_wire(data, state) {
    WFrame(frame, next) ->
      case restarts(frame) {
        True -> restart(frame, next)
        False -> Continue(notice(next, handle_frame(frame, next)))
      }
    WHello(greeting, next) ->
      case hello(greeting, next) {
        Ok(greeted) -> Continue(notice(next, greeted))
        Error(#(reason, kept)) -> {
          native.log(KernelLink(reason))
          conn_close(kept.conn)
          bridge_lost(kept, False)
        }
      }
    WPong(seq, next) -> Continue(probe_answered(seq, next))
    WRefused(reason, next) -> {
      native.log(KernelRefusedAttach(reason))
      halted(abandon(next))
    }
    WSkip(next) -> Continue(next)
    WInvalid -> halted(abandon(state))
  }
}

fn caller_down(down: process.Down, state: State) -> Next {
  case state.active {
    Some(active) if active.caller == down.monitor ->
      Continue(interrupt_active(state, wire.Cancelled))
    _ ->
      case remove_stop_caller(down.monitor, state) {
        Ok(next) -> Continue(next)
        // The owner, or anything else this driver watched: let the kernel
        // and its jobs go.
        Error(Nil) -> halted(abandon(state))
      }
  }
}

// ---- connection loss and reattach ----

/// The connection went away. "Gone" from the bridge says the kernel is gone
/// too. Anything else is a dropped connection, and the kernel is attached
/// again.
fn bridge_lost(state: State, gone_reported: Bool) -> Next {
  case gone_reported && gone(state) {
    True ->
      halted(
        abandon(notice(
          state,
          State(..state, conn: None, exited: True, lost: True),
        )),
      )
    False -> {
      let lost =
        lost_at(reattach_later(State(..state, conn: None, busy: False)))
      Continue(notice(state, lost))
    }
  }
}

/// Arms the one reattach timer. Only the message carrying the latest token
/// is acted on, so a timer armed for an earlier loss cannot spend a later
/// try.
fn reattach_later(state: State) -> State {
  let token = reference.new()
  let _timer =
    state.clock.after(
      albedo_clock.delay_ms(backoff(state)),
      ReattachTimer(token),
    )
  State(..state, reattach: Some(token))
}

fn place(state: State) -> recovery.Place {
  case state.remote {
    None -> recovery.Local
    Some(_) -> recovery.Remote
  }
}

/// Remote grace starts once. Later connection failures cannot extend it.
fn lost_at(state: State) -> State {
  State(
    ..state,
    give_up: recovery.lost_at(
      place(state),
      state.give_up,
      state.grace,
      state.clock.now(),
    ),
  )
}

fn backoff(state: State) -> Int {
  recovery.backoff(place(state), state.retries)
}

fn reattach(state: State) -> Next {
  case
    recovery.reattach(
      place(state),
      state.retries,
      state.give_up,
      state.clock.now(),
    )
  {
    recovery.Expire -> halted(expire(state))
    recovery.Orphan -> {
      native.log(KernelUnreachable(state.kernel, link_orphan(state)))
      let _released = release(state)
      Halt
    }
    recovery.AttachAgain -> attach_again(state)
  }
}

/// A remote kernel unreachable for longer than its grace has exited by
/// itself and reaped its own jobs: forget it without reaching for the host.
fn expire(state: State) -> Nil {
  // A remote kernel past its grace ended on its own host; this daemon only
  // learns it is gone, and cannot say what ended it.
  note_stop(state, None, restart_log.Unknown)
  let _forgotten = link_forget(release(state))
  Nil
}

/// Stops owning the kernel without touching it: a waiting cell hears it is
/// lost.
fn release(state: State) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Error(Lost))
    }
    None -> Nil
  }
  state
}

fn attach_again(state: State) -> Next {
  let tried = State(..state, retries: state.retries + 1)
  case open_bridge(state, AttachMode) {
    Ok(opened) ->
      Continue(notice(
        state,
        await_hello(State(..opened, retries: tried.retries)),
      ))
    Error(reason) -> {
      native.log(BridgeFailed(reason))
      Continue(reattach_later(tried))
    }
  }
}

/// No hello on an open local connection. A kernel whose process is gone is
/// let go as one the bridge found gone. A stopped one counts as a failed
/// try, so its tries run out. A busy one (a long call holding the GIL, say)
/// is waited for on this connection without spending tries, since ending it
/// would lose its computation.
fn no_hello(state: State) -> Next {
  case recovery.no_hello(held_up(state)) {
    recovery.ConfirmLoss -> {
      conn_close(state.conn)
      bridge_lost(state, True)
    }
    recovery.RetryConnection -> {
      conn_close(state.conn)
      bridge_lost(state, False)
    }
    recovery.AwaitHello ->
      Continue(notice(state, await_hello(State(..state, busy: True))))
  }
}

fn local_pid(state: State) -> Option(Int) {
  case state.target {
    Some(supervision.Proc(pid: Some(pid), ..)) if pid > 1 -> Some(pid)
    _ -> None
  }
}

/// Whether "no kernel there" is proof. A local kernel whose process is
/// still there is not gone: macOS refuses a connect once a kernel that
/// stopped accepting has a full backlog, which Linux does not refuse.
fn gone(state: State) -> Bool {
  case state.remote, local_pid(state) {
    None, Some(pid) ->
      recovery.confirmed_gone(recovery.Local, process_probe.exists(pid))
    _, _ -> True
  }
}

/// What the recorded process is doing: gone, stopped, or busy (anything
/// else, including a state that could not be read).
fn held_up(state: State) -> recovery.Reachability {
  case local_pid(state) {
    Some(pid) -> process_probe.reachability(pid)
    None -> recovery.Busy
  }
}

/// A local kernel greets at once. One that does not is looked at again
/// after the longest backoff. A remote attach waits on ssh.
fn await_hello(state: State) -> State {
  case state.remote, state.conn {
    None, Some(conn) -> {
      let _timer =
        state.clock.after(
          albedo_clock.delay_ms(reattach_max_ms),
          HelloTimeout(conn),
        )
      state
    }
    _, _ -> state
  }
}

fn hello_deadline(state: State, mode: Mode, deadline: Int) -> Int {
  recovery.hello_deadline(
    place(state),
    mode == AttachMode && !state.greeted,
    state.hello_by,
    deadline,
  )
}

// ---- the wire ----

type Wired {
  WFrame(kernel_frame.Frame, State)
  WHello(Dynamic, State)
  WPong(Int, State)
  WRefused(Dynamic, State)
  WSkip(State)
  WInvalid
}

fn read_wire(data: BitArray, state: State) -> Wired {
  case wire.decode(data) {
    wire.Framed(seq, ack, frame) -> read_framed(seq, ack, frame, state)
    wire.Acked(ack) -> WSkip(acknowledged(ack, state))
    wire.Pong(seq) -> WPong(seq, state)
    wire.Hello(greeting) -> WHello(greeting, state)
    wire.BridgeBundle(bundle) ->
      WSkip(
        State(
          ..state,
          bundle: decode.run(bundle, decode.string) |> option.from_result,
        ),
      )
    wire.Refused(reason) -> WRefused(reason, state)
    wire.Invalid -> WInvalid
  }
}

fn read_framed(
  seq: Int,
  ack: Option(Int),
  frame: Dynamic,
  state: State,
) -> Wired {
  let next = acknowledged(ack, state)
  case seq > next.in_seq {
    False -> WSkip(schedule_ack(next))
    True -> {
      let next = schedule_ack(State(..next, in_seq: seq))
      let received = kernel_frame.read(frame)
      case received.kind {
        kernel_frame.Blob ->
          WSkip(State(..next, blobs: blobs.add(next.blobs, frame)))
        _ -> {
          let #(received, held) =
            blobs.resolve(next.blobs, received, next.link.read_media)
          WFrame(received, State(..next, blobs: held))
        }
      }
    }
  }
}

/// The kernel has everything up to `ack`. The next frame the outbox saves
/// drops those from it in the same commit. Until then they would only be
/// resent, and the kernel drops frames it has seen.
fn acknowledged(ack: Option(Int), state: State) -> State {
  case ack {
    Some(ack) if ack > state.kack -> State(..state, kack: ack)
    _ -> state
  }
}

fn schedule_ack(state: State) -> State {
  use <- bool.guard(when: state.flush_armed, return: state)
  let _timer = state.clock.after(albedo_clock.delay_ms(ack_delay_ms), FlushAck)
  State(..state, flush_armed: True)
}

fn flush_ack(state: State) -> State {
  case state.in_seq > state.acked {
    True -> {
      write(state, string_tree.from_string(wire.ack_frame(state.in_seq)))
      State(..state, acked: state.in_seq, flush_armed: False)
    }
    False -> State(..state, flush_armed: False)
  }
}

/// A (re)attach answered: drop what the kernel already has, resend the
/// rest, and take its word for its identity and the jobs it still owns.
fn hello(greeting: Dynamic, state: State) -> Result(State, #(String, State)) {
  let acked = skew(greeting, acknowledged(wire.ack_of(greeting), state))
  // A record an older daemon wrote did not count replies to replayable
  // calls, so its last seq can lag what the kernel has seen. Numbering on
  // from it would make the kernel drop the next frames as repeats, both
  // those numbered from it before this hello and those after.
  use numbered <- result.try(
    renumber_unsent(acked)
    |> result.map_error(fn(reason) { #(reason, State(..state, greeted: False)) }),
  )
  let state =
    State(
      ..numbered,
      out: int.max(numbered.out, numbered.kack),
      unsent: None,
      greeted: False,
    )
  use _ <- result.try(
    replay_outbox(state) |> result.map_error(fn(reason) { #(reason, state) }),
  )
  // A kernel that greets can run Python: a probe it owed is forgiven.
  let state =
    probe_reset(
      State(
        ..state,
        retries: 0,
        give_up: None,
        greeted: True,
        busy: False,
        kernel_bundle: field_string(greeting, "bundle"),
      ),
    )
  Ok(hello_facts(greeting, state))
}

fn replay_outbox(state: State) -> Result(Nil, String) {
  case state.stale {
    // Frames written for another protocol mean nothing to this kernel: they
    // are dropped, not replayed, and the kernel is swapped out.
    Some(Protocol) -> {
      let _acked = link_ack(state, state.out)
      Ok(Nil)
    }
    _ -> {
      use pending <- result.try(link_result(guarded(state, state.link.pending)))
      list.each(pending, fn(frame) {
        case frame.0 > state.kack {
          True -> write_envelope(state, frame.0, frame.1)
          False -> Nil
        }
      })
      Ok(Nil)
    }
  }
}

fn hello_facts(greeting: Dynamic, state: State) -> State {
  let target = supervision.target_of(greeting)
  let epoch =
    decode.run(greeting, decode.at(["epoch"], decode.int)) |> result.unwrap(0)
  link_record(state, identity_fields(target, Some(epoch)))
  let jobs =
    decode.run(greeting, decode.at(["jobs"], decode.list(decode.dynamic)))
    |> result.unwrap([])
    |> list.filter(is_map)
  let tracked =
    list.fold(
      jobs,
      State(
        ..state,
        target: Some(target),
        hook_scope_epoch: case field_true(greeting, "hook_scope") {
          True -> Some(epoch)
          False -> None
        },
        quiescent: field_true(greeting, "quiescent"),
        bloated: field_true(greeting, "bloated"),
      ),
      fn(acc, job) { track(kernel_frame.read(job), acc) },
    )
  let cells = case decode.run(greeting, decode.at(["cells"], decode.int)) {
    Ok(cells) if cells >= 0 -> cells
    _ -> 0
  }
  let background =
    parse_background_cells(field_dynamic(greeting, "background_cells"))
  let counted = fn(name) {
    case field_dynamic(greeting, name) {
      None -> Ok(0)
      Some(value) ->
        case decode.run(value, decode.int) {
          Ok(count) if count >= 0 -> Ok(count)
          _ -> Error(Nil)
        }
    }
  }
  // A kernel from before awaited counts says none of its remote jobs wake
  // it.
  case counted("external"), counted("awaited_external") {
    Ok(external), Ok(awaited) ->
      State(
        ..tracked,
        external:,
        awaited_external: awaited,
        external_jobs: remote_jobs(field_dynamic(greeting, "external_jobs")),
        cells:,
        background_cells: background,
      )
    _, _ -> State(..tracked, cells:, background_cells: background)
  }
}

/// Frames numbered while the kernel was not greeted were never written. If
/// a lagging record numbered any at or below what the kernel has seen, move
/// them all, in order, to just past it.
fn renumber_unsent(state: State) -> Result(State, String) {
  case state.stale, state.unsent {
    Some(Protocol), _ -> Ok(state)
    _, Some(first) if first <= state.kack -> {
      let by = state.kack + 1 - first
      link_result(guarded(state, fn() { state.link.renumber(first, by) }))
      |> result.map(fn(_) { State(..state, out: state.out + by) })
    }
    _, _ -> Ok(state)
  }
}

/// The identity fields a link record keeps.
fn identity_fields(target: Proc, epoch: Option(Int)) -> Dynamic {
  let fields =
    [
      #("pid", option.map(target.pid, dynamic.int)),
      #("pgid", option.map(target.pgid, dynamic.int)),
      #("leader", option.map(target.leader, dynamic.string)),
      #("epoch", option.map(epoch, dynamic.int)),
    ]
    |> list.filter_map(fn(field) {
      case field.1 {
        Some(value) -> Ok(#(dynamic.string(field.0), value))
        None -> Error(Nil)
      }
    })
  dynamic.properties(fields)
}

/// A kernel speaking another protocol, or running another bundle than the
/// bridge that reached it, is stale: the session swaps it at its next idle
/// moment. A protocol difference outranks a bundle one.
/// What a kernel's hello says it is out of step with: the protocol it
/// declares, or none, and the bundle it runs against the one expected. The
/// protocol is checked first, since a kernel on another protocol cannot be
/// trusted to name its bundle.
pub fn skew_of(
  declared_protocol: Result(Int, a),
  bundle: Option(String),
  expected: Option(String),
) -> Option(Stale) {
  case declared_protocol, bundle {
    Ok(declared), _ if declared != protocol -> Some(Protocol)
    Error(_), _ -> Some(Protocol)
    _, bundle if bundle != expected -> Some(Bundle)
    _, _ -> None
  }
}

/// A kernel found stale for `found` after `previous`: another protocol is
/// never forgotten, since only its frozen frames work.
pub fn restale(previous: Option(Stale), found: Stale) -> Stale {
  case previous {
    Some(Protocol) -> Protocol
    _ -> found
  }
}

fn skew(greeting: Dynamic, state: State) -> State {
  let declared_protocol =
    decode.run(greeting, decode.at(["protocol"], decode.int))
  let expected = case state.expected_bundle {
    Some(_) as expected -> expected
    None -> state.bundle
  }
  let found =
    skew_of(declared_protocol, field_string(greeting, "bundle"), expected)
  case found {
    None -> state
    Some(found) -> {
      native.log(KernelSkew(
        state.kernel,
        found,
        field_dynamic(greeting, "protocol") |> option.unwrap(none_atom()),
        field_dynamic(greeting, "bundle") |> option.unwrap(none_atom()),
      ))
      State(..state, stale: Some(restale(state.stale, found)))
    }
  }
}

// ---- kernel frames ----

/// One kernel frame. Test supports drive this directly.
pub fn handle_frame(received: kernel_frame.Frame, state: State) -> State {
  let frame = received.body
  case received.kind, received.id {
    kernel_frame.Done(status), Some(id) ->
      handle_done_frame(received, id, status, frame, state)
    kernel_frame.JobStop, Some(id) -> handle_job_stop_frame(id, frame, state)
    kernel_frame.Answer(ask), Some(rid) ->
      handle_answer_frame(ask, rid, frame, state)
    kernel_frame.Call, Some(id) -> receive_host_call(id, frame, state)
    kernel_frame.Job, _ -> journal(frame, track(received, state))
    kernel_frame.Cells, _ -> handle_cells_frame(received, frame, state)
    kernel_frame.Jobs, _ -> receive_job_counts(received, state)
    kernel_frame.Trace, _ -> journal(frame, state)
    _, _ -> track(received, state)
  }
}

fn handle_done_frame(
  received: kernel_frame.Frame,
  id: String,
  status: Option(cell_status.CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  case state.active {
    Some(active) if active.id == id -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Ok(encode_dynamic(frame)))
      ended(id, status, State(..state, active: None))
    }
    _ if id != "snapshot" && id != "restore" ->
      journal_detached_done(id, status, frame, state)
    _ -> track(received, state)
  }
}

fn journal_detached_done(
  id: String,
  status: Option(cell_status.CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  // A result nobody waits for any more: the caller gave up while the
  // kernel was out of reach, or was answered here while the kernel could
  // not say anything. Journal it, so the retained cell shows what
  // happened. A cell backgrounded here also gets the wake the kernel
  // sends for its own.
  let wake = case dict.get(state.running, id), status {
    Ok(Running(synthesized: True, summary:, ..)), Some(status)
      if status != cell_status.Backgrounded
    -> [
      Ended(
        id,
        status,
        decode.run(frame, decode.at(["duration"], number()))
          |> result.unwrap(0.0),
        summary,
        "",
      ),
    ]
    _, _ -> []
  }
  let host = state.host
  process.spawn_unlinked(fn() {
    let _finished =
      host_call(
        host,
        "cells.finish",
        dynamic.properties([
          #(dynamic.string("id"), dynamic.string(id)),
          #(dynamic.string("outcome"), frame),
        ]),
      )
    announce(host, wake)
  })
  ended(id, status, state)
}

fn handle_cells_frame(
  received: kernel_frame.Frame,
  frame: Dynamic,
  state: State,
) -> State {
  case decode.run(frame, decode.at(["live"], decode.int)) {
    Ok(live) if live >= 0 -> {
      // No live cell means every backgrounded one ended, however it
      // reported it.
      let #(running, background) = case live {
        0 -> #(dict.new(), [])
        _ -> #(
          state.running,
          parse_background_cells(field_dynamic(frame, "background_cells")),
        )
      }
      State(
        ..state,
        cells: live,
        running:,
        background_cells: background,
        quiescent: field_true(frame, "quiescent"),
        bloated: field_true(frame, "bloated"),
      )
    }
    _ -> track(received, state)
  }
}

fn receive_host_call(id: String, frame: Dynamic, state: State) -> State {
  let state = finished_call(frame, state)
  let replayable = field_string(frame, "method") == Some("cells.started")
  case dict.has_key(state.calls, id), replayable {
    // Already running here: its reply reaches the kernel through the
    // outbox.
    True, _ -> state
    // It answers a resend the way it answered the first: run it again.
    False, True -> handle_call(id, frame, True, state)
    False, False ->
      case link_call(state, id) {
        link.Answered -> state
        // It ran, but its reply is gone: fail it rather than run it twice
        // or leave the cell waiting for an answer that never comes.
        link.Dropped ->
          host_reply(
            id,
            wire.failed_reply(
              "unknown",
              "this call's reply was dropped while the kernel was detached; its outcome is unknown",
            ),
            state,
          )
        link.Unknown ->
          host_reply(
            id,
            wire.failed_reply(
              "unknown",
              "albedo restarted while this call ran; its outcome is unknown",
            ),
            state,
          )
        link.Unavailable ->
          host_reply(
            id,
            wire.failed_reply(
              "unavailable",
              "the kernel ledger is unavailable; could not verify call state",
            ),
            state,
          )
        link.Fresh -> handle_call(id, frame, False, state)
      }
  }
}

fn receive_job_counts(received: kernel_frame.Frame, state: State) -> State {
  let frame = received.body
  case decode.run(frame, decode.at(["live"], decode.int)) {
    Ok(live) if live >= 0 ->
      case field_dynamic(frame, "awaited") {
        None ->
          State(
            ..state,
            external: live,
            awaited_external: 0,
            external_jobs: remote_jobs(field_dynamic(frame, "items")),
          )
        Some(value) ->
          case decode.run(value, decode.int) {
            Ok(awaited) if awaited >= 0 ->
              State(
                ..state,
                external: live,
                awaited_external: awaited,
                external_jobs: remote_jobs(field_dynamic(frame, "items")),
              )
            _ -> State(..state, external: live)
          }
      }
    _ -> track(received, state)
  }
}

/// Runs one fresh host call off the driver. A replayable one carries its
/// call id to the host, which answers a resent call the way it answered the
/// first.
fn handle_call(
  id: String,
  frame: Dynamic,
  replayable: Bool,
  state: State,
) -> State {
  case field_string(frame, "method"), field_dynamic(frame, "args") {
    Some(method), Some(args) -> {
      let parent = ticks(process.self())
      let sent = case replayable && is_map(args) {
        True -> maps_put(dynamic.string("call"), dynamic.string(id), args)
        False -> args
      }
      let host = state.host
      // Work requests never block interrupt or timeout handling.
      process.spawn_unlinked(fn() {
        process.send(parent, HostReply(id, host_call(host, method, sent)))
      })
      State(..state, calls: dict.insert(state.calls, id, replayable))
    }
    _, _ ->
      host_reply(
        id,
        wire.failed_reply("invalid", "invalid host request"),
        state,
      )
  }
}

/// Answers a host call through the outbox. Test supports drive this
/// directly.
pub fn host_reply(id: String, reply: String, state: State) -> State {
  let seq = state.out + 1
  let frame = wire.encode(wire.Reply(id:, value: reply))
  let persisted = case dict.get(state.calls, id) {
    // Lost with the daemon, it is answered again when the kernel resends.
    // Its seq is still recorded: a restarted daemon that numbered its next
    // frame from below it would have the kernel drop that frame as a repeat.
    // Until the kernel greets it is saved too, so the hello sends it.
    Ok(True) if state.greeted -> link_number(state, seq)
    _ -> link_reply(state, id, seq, frame)
  }
  case persisted {
    Ok(Nil) -> {
      let state = deliver(state, seq, frame)
      State(
        ..state,
        calls: dict.delete(state.calls, id),
        out: seq,
        acked: state.in_seq,
        kdropped: state.kack,
      )
    }
    Error(_) -> State(..state, calls: dict.delete(state.calls, id))
  }
}

/// One host call's reply, with the fixed fallback when the host fails.
fn host_call(
  host: fn(String, Dynamic) -> String,
  method: String,
  args: Dynamic,
) -> String {
  case albedo_protect.attempt(fn() { host(method, args) }) {
    Ok(answer) -> answer
    Error(_) -> wire.failed_reply("unavailable", "runtime unavailable")
  }
}

/// Job ownership bookkeeping shared by the loop and the startup and shutdown
/// drains: a started job's group is recorded, and a job proven gone releases
/// its group.
fn track(received: kernel_frame.Frame, state: State) -> State {
  let frame = received.body
  case received.kind, received.id {
    kernel_frame.JobStart, Some(id) ->
      case decode.run(frame, decode.at(["pgid"], decode.int)) {
        Ok(pgid) if pgid > 1 -> {
          let group =
            supervision.Proc(
              ..supervision.group_of(frame),
              started: Some(state.clock.wall()),
            )
          owns(state, dict.insert(state.groups, id, group))
        }
        _ -> state
      }
    // A job keeps its entry while its group survives, so cleanup failures
    // stay owned.
    kernel_frame.Job, Some(id) ->
      case field_dynamic(frame, "cleanup") {
        None -> state
        Some(cleanup) ->
          case decode.run(cleanup, decode.at(["gone"], decode.bool)) {
            Ok(True) -> owns(state, dict.delete(state.groups, id))
            _ -> {
              native.log(JobCleanupFailed(id, cleanup))
              state
            }
          }
      }
    kernel_frame.Cleanup, _ ->
      case field_dynamic(frame, "failures") {
        Some(failures) -> {
          native.log(KernelCleanupFailed(failures))
          state
        }
        None -> state
      }
    _, _ -> state
  }
}

fn handle_job_stop_frame(id: String, frame: Dynamic, state: State) -> State {
  case dict.get(state.stopping, id) {
    Error(Nil) -> state
    Ok(waiters) -> {
      let answer = decode_job_stop_answer(frame)
      list.each(waiters, fn(waiter) {
        let _cancelled = process.cancel_timer(waiter.timer)
        process.demonitor_process(waiter.caller)
        process.send(waiter.reply, answer)
      })
      State(..state, stopping: dict.delete(state.stopping, id))
    }
  }
}

fn decode_job_stop_answer(frame: Dynamic) -> Result(Nil, StopError) {
  case
    decode.run(frame, decode.at(["ok"], decode.bool)),
    decode.run(frame, decode.at(["code"], decode.string))
  {
    Ok(True), _ -> Ok(Nil)
    _, Ok("not_found") -> Error(JobNotFound)
    _, _ ->
      case field_dynamic(frame, "error") {
        None -> Error(StopFailed("could not stop remote job"))
        Some(error) ->
          case decode.run(error, decode.string) {
            Ok(text) -> Error(StopFailed(text))
            Error(_) -> Error(StopFailed(native.term_text(error)))
          }
      }
  }
}

fn handle_answer_frame(
  ask: kernel_frame.AskKind,
  rid: String,
  frame: Dynamic,
  state: State,
) -> State {
  case dict.get(state.asking, rid) {
    // Answered after its deadline. The turn took the stand-in, so a
    // result the claim carries goes to the journal, as an unclaimed
    // done would.
    Error(Nil) -> {
      record_late_claim(state.host, ask, frame)
      state
    }
    Ok(asker) -> {
      let _cancelled = process.cancel_timer(asker.timer)
      let answer =
        maps_without([dynamic.string("type"), dynamic.string("id")], frame)
      process.send(asker.reply, Ok(encode_dynamic(answer)))
      State(..state, asking: dict.delete(state.asking, rid))
    }
  }
}

fn record_late_claim(
  host: fn(String, Dynamic) -> String,
  ask: kernel_frame.AskKind,
  frame: Dynamic,
) -> Nil {
  case ask, recovery.late_claim(frame) {
    kernel_frame.CellClaim, Some(#(cell, done)) -> {
      process.spawn_unlinked(fn() {
        host_call(
          host,
          "cells.finish",
          dynamic.properties([
            #(dynamic.string("id"), dynamic.string(cell)),
            #(dynamic.string("outcome"), done),
          ]),
        )
      })
      Nil
    }
    _, _ -> Nil
  }
}

/// The groups are recorded as they change, so a daemon that finds the
/// kernel dead after a restart can still end them.
fn owns(state: State, groups: Dict(String, Proc)) -> State {
  use <- bool.guard(when: groups == state.groups, return: state)
  link_own(state, supervision.groups_json(groups))
  State(..state, groups:)
}

/// The newest 100 job and trace frames, what `events` hands out.
fn journal(frame: Dynamic, state: State) -> State {
  State(
    ..state,
    events: list.take([encode_dynamic(frame), ..state.events], 100),
  )
}

/// Sequences, persists, and (when attached) writes one frame.
fn send(
  message: wire.Outgoing,
  state: State,
) -> Result(State, #(String, State)) {
  send_encoded(wire.encode(message), state, None)
}

fn send_encoded(
  frame: String,
  state: State,
  cell: Option(#(String, String)),
) -> Result(State, #(String, State)) {
  let seq = state.out + 1
  case link_persist(state, seq, frame, cell) {
    Ok(Nil) -> {
      let state = deliver(state, seq, frame)
      Ok(State(..state, out: seq, acked: state.in_seq, kdropped: state.kack))
    }
    Error(reason) -> Error(#(reason, state))
  }
}

/// Writes a numbered frame to a greeted kernel. Until the kernel greets,
/// the frame waits for the hello, which sends every frame the kernel has
/// not seen: written now, under a seq a lagging record gave it, the kernel
/// could drop it, or take it and then take it again renumbered.
fn deliver(state: State, seq: Int, frame: String) -> State {
  case state.greeted {
    True -> {
      write_envelope(state, seq, frame)
      state
    }
    False ->
      State(..state, unsent: case state.unsent {
        None -> Some(seq)
        kept -> kept
      })
  }
}

fn send_best_effort(message: wire.Outgoing, state: State) -> State {
  case send(message, state) {
    Ok(sent) -> sent
    Error(#(_, kept)) -> kept
  }
}

fn write_envelope(state: State, seq: Int, frame: String) -> Nil {
  write(state, wire.envelope(seq, state.in_seq, frame))
}

fn write(state: State, data: StringTree) -> Nil {
  case state.conn {
    None -> Nil
    Some(conn) -> conn_send(conn, bytes_tree.from_string_tree(data))
  }
}

fn interrupt_active(state: State, reason: wire.InterruptReason) -> State {
  case state.active {
    None -> state
    Some(active) -> {
      let _timer =
        state.clock.after(albedo_clock.delay_ms(2000), CellKill(active.tag))
      send_best_effort(wire.Interrupt(id: active.id, reason:), state)
    }
  }
}

fn answer_detached(state: State) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Error(Detached))
      State(..state, active: None)
    }
    None -> state
  }
}

// ---- liveness probes, and the kernels they find wedged ----
// (robot-docs/kernel.md, "Unresponsive kernels")

/// What the driver remembers of a cell it sent: its deadline, when it went,
/// its first line for the displays the kernel would have written, and
/// whether the kernel journals it.
fn starting(id: String, data: String, timeout: Int, state: State) -> State {
  let command = {
    use code <- decode.field("code", decode.string)
    use durable <- decode.optional_field("durable", False, durable_flag())
    decode.success(#(code, durable))
  }
  case json.parse(data, command) {
    Ok(#(code, durable)) ->
      State(
        ..state,
        started: dict.insert(
          state.started,
          id,
          Started(
            timeout:,
            at: state.clock.now(),
            summary: first_line(code),
            durable:,
            started_at: state.clock.wall(),
            title: cell_title.first_line(code),
          ),
        ),
      )
    // A snapshot or restore: no cell to background or journal.
    Error(_) -> state
  }
}

fn durable_flag() -> decode.Decoder(Bool) {
  decode.one_of(decode.bool, [decode.success(False)])
}

/// The cell's first line that is not blank or a comment
/// (`albedo_cells.first_line`).
fn first_line(code: String) -> String {
  case
    lines(code)
    |> list.map(string.trim)
    |> list.find(fn(line) { line != "" && !string.starts_with(line, "#") })
  {
    Ok(line) -> scalars.take(line, 200)
    Error(Nil) -> "python cell"
  }
}

/// A cell answered as backgrounded runs on, with its deadline kept here.
/// Any other result ends the driver's interest in it.
fn ended(id: String, status: Option(CellStatus), state: State) -> State {
  case status {
    Some(cell_status.Backgrounded) ->
      case dict.get(state.started, id) {
        Ok(entry) -> backgrounded(id, entry, False, state)
        Error(Nil) -> state
      }
    _ ->
      State(
        ..state,
        started: dict.delete(state.started, id),
        running: dict.delete(state.running, id),
      )
  }
}

/// A journaled cell's end is the `cells.finish` call the kernel makes here.
fn finished_call(frame: Dynamic, state: State) -> State {
  case
    field_string(frame, "method"),
    decode.run(frame, decode.at(["args", "id"], decode.string))
  {
    Some("cells.finish"), Ok(id) ->
      State(..state, running: dict.delete(state.running, id))
    _, _ -> state
  }
}

/// The kernel's own deadline timer is a thread, which native code holding
/// the interpreter keeps from running, so a backgrounded cell keeps its
/// deadline here as well: past it, and a grace in which the kernel's own
/// interrupt would have landed, the driver interrupts the cell itself, and
/// ends the kernel if the cell still runs after that. The deadline is wall
/// time, as the kernel's is, and only the grace runs on the test clock, so a
/// healthy kernel always ends the cell first. A cell backgrounded here
/// because the kernel could not say so is the driver's alone: its timer is
/// known to be held, so there is no grace, and its deadline runs on the
/// test clock as a waiting cell's does.
fn backgrounded(
  id: String,
  entry: Started,
  synthesized: Bool,
  state: State,
) -> State {
  let left = int.max(0, entry.at + entry.timeout - state.clock.now())
  let due = case synthesized {
    True -> albedo_clock.delay_ms(left)
    False -> left + albedo_clock.delay_ms(backstop_grace_ms)
  }
  let token = reference.new()
  let _timer = state.clock.after(due, Backstop(id, token))
  State(
    ..state,
    running: dict.insert(
      state.running,
      id,
      Running(
        timeout: entry.timeout,
        at: entry.at,
        started_at: entry.started_at,
        summary: entry.summary,
        title: entry.title,
        durable: entry.durable,
        synthesized:,
        timer: token,
      ),
    ),
    started: dict.delete(state.started, id),
  )
}

/// Acts only on the timer the cell was last backgrounded with.
fn backstop(id: String, token: Reference, state: State) -> State {
  case dict.get(state.running, id), state.conn {
    Ok(cell), None if cell.timer == token -> {
      // Out of reach: the kernel keeps running it. Look again once attached.
      let _timer =
        state.clock.after(
          albedo_clock.delay_ms(reattach_max_ms),
          Backstop(id, token),
        )
      state
    }
    Ok(cell), Some(_) if cell.timer == token -> {
      let _timer =
        state.clock.after(
          albedo_clock.delay_ms(backstop_kill_ms),
          BackstopKill(id, token),
        )
      send_best_effort(wire.Interrupt(id:, reason: wire.Deadline), state)
    }
    _, _ -> state
  }
}

/// Whether the kernel has work the probe should watch: a cell someone waits
/// for, cells it reported live, backgrounded cells kept to their deadline,
/// or a hello still owed since the daemon restarted.
fn watched(state: State) -> Bool {
  option.is_some(state.active)
  || state.cells > 0
  || !dict.is_empty(state.running)
  || state.busy
}

/// One probe timer at a time, only while attached with watched work. It is
/// armed on the way into every receive, so no path has to remember it. An
/// idle attached kernel costs nothing.
fn arm_probe(state: State) -> State {
  case state.probe_armed, state.conn {
    False, Some(_) ->
      case watched(state) {
        True -> {
          let _timer =
            state.clock.after(albedo_clock.delay_ms(probe_ms), ProbeTick)
          State(..state, probe_armed: True)
        }
        False -> state
      }
    _, _ -> state
  }
}

type Probed {
  Continued(State)
  /// The kernel was ended, and the driver with it.
  Over
}

/// A tick: with no ping out, send one. With one unanswered, count a miss
/// and, past the bound, read the process to say why.
fn probe_tick(state: State) -> Probed {
  case state.conn, watched(state), state.probe_outstanding {
    None, _, _ | _, False, _ -> Continued(probe_reset(state))
    _, True, None -> Continued(probe_send(state))
    _, True, Some(_) -> probe_missed(state)
  }
}

fn probe_reset(state: State) -> State {
  State(..state, probe_outstanding: None, probe_misses: 0, probe_cpu: None)
}

/// Not sequenced or persisted: a probe means nothing after a reattach.
fn probe_send(state: State) -> State {
  let seq = state.probe_seq + 1
  write(state, string_tree.from_string(wire.ping(seq)))
  State(..state, probe_seq: seq, probe_outstanding: Some(seq))
}

/// The kernel answered: it can run Python, whatever its cell is doing.
fn probe_answered(seq: Int, state: State) -> State {
  use <- bool.guard(when: state.probe_outstanding != Some(seq), return: state)
  case state.unresponsive {
    Some(verdict) ->
      native.log(KernelAnsweringAgain(
        state.kernel,
        verdict,
        probe_detail(state),
      ))
    None -> Nil
  }
  probe_reset(State(..state, unresponsive: None))
}

fn probe_missed(state: State) -> Probed {
  let misses = state.probe_misses + 1
  let now = state.clock.now()
  let sample = sample(state)
  let first = wedge.window(state.probe_cpu, sample, now)
  let state = State(..state, probe_misses: misses, probe_cpu: first)
  case misses >= probe_misses_bound {
    True ->
      judged(
        wedge.classify(option.is_some(state.remote), sample, first, now),
        state,
      )
    False -> Continued(state)
  }
}

/// A verdict informs and a deadline ends. Native code holding the
/// interpreter may still return, and ending it would lose the namespace, so
/// nothing is ended on the verdict alone. A kernel nothing bounds that is
/// asleep or stopped is given the idle limit, as an orphan is. The verdict
/// is said once in the log, and to a waiting caller whose cell has run past
/// the background threshold, since the kernel's own background reply cannot
/// get out.
fn judged(verdict: wedge.Verdict, state: State) -> Probed {
  case verdict {
    // The relay reports the closed socket in a moment.
    wedge.Gone -> Continued(state)
    _ -> {
      case state.unresponsive {
        None ->
          native.log(KernelUnresponsive(
            state.kernel,
            verdict,
            probe_detail(state),
          ))
        Some(_) -> Nil
      }
      let state = State(..state, unresponsive: Some(verdict))
      case wedge.idle(verdict, unbounded(state), silent_ms(state)) {
        True -> {
          wedged(Idle(verdict), state)
          Over
        }
        False -> Continued(synthesize_background(verdict, state))
      }
    }
  }
}

fn unbounded(state: State) -> Bool {
  state.active == None && dict.is_empty(state.running)
}

fn silent_ms(state: State) -> Int {
  wedge.silent_ms(state.probe_cpu, state.clock.now())
}

fn synthesize_background(verdict: wedge.Verdict, state: State) -> State {
  case state.active {
    Some(active) -> {
      let now = state.clock.now()
      let threshold = wedge.background_threshold_ms()
      case dict.get(state.started, active.id) {
        Ok(entry) if now - entry.at >= threshold -> {
          let _cancelled = process.cancel_timer(active.timer)
          process.demonitor_process(active.caller)
          let note =
            wedge.unresponsive_note(
              verdict,
              active.id,
              entry.timeout,
              silent_ms(state),
            )
          process.send(
            active.reply,
            Ok(done_json(
              active.id,
              cell_status.Backgrounded,
              seconds(now - entry.at),
              note,
            )),
          )
          backgrounded(active.id, entry, True, State(..state, active: None))
        }
        _ -> state
      }
    }
    None -> state
  }
}

/// Ends a kernel past what bounded it: say so to whoever waits, journal the
/// cells backgrounded here and wake the session for them, and end it with
/// its jobs. The driver exits. The session's next open boots a fresh
/// kernel, which restores the namespace last saved to disk.
fn wedged(why: Why, state: State) -> Nil {
  native.log(KernelWedged(state.kernel, why, probe_detail(state)))
  note_stop(state, None, restart_log.Unresponsive)
  let note = wedged_note(why, state)
  let state = answer_wedged(note, state)
  journal_wedged(note, state)
  // A shutdown frame cannot be read by it: straight to the signal ladder.
  conn_close(state.conn)
  report(
    Wedged,
    shutdown(State(..state, conn: None), escalate_term_ms, escalate_kill_ms),
  )
}

/// Whether a done frame asks for a new kernel.
fn restarts(frame: kernel_frame.Frame) -> Bool {
  case frame.kind {
    kernel_frame.Done(_) ->
      decode.run(frame.body, decode.at(["restart"], decode.bool)) == Ok(True)
    _ -> False
  }
}

/// A cell's threads kept the kernel past its memory cap after the cap
/// interrupted it (`albedo_cells.stop_threads`), and its done frame asks for
/// a new kernel. The kernel and its jobs end first and the caller hears the
/// result after, so the session's next cell finds this driver gone and
/// boots a fresh kernel.
fn restart(frame: kernel_frame.Frame, state: State) -> Next {
  let done = maps_without([dynamic.string("restart")], frame.body)
  case frame.id, state.active {
    Some(id), Some(active) if active.id == id -> {
      native.log(KernelRestart(state.kernel, MemoryCap))
      note_stop(state, None, restart_log.CapExceeded)
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      report(
        Restart,
        shutdown(
          State(..state, active: None),
          supervision.term_ms,
          supervision.kill_ms,
        ),
      )
      process.send(active.reply, Ok(encode_dynamic(done)))
      Halt
    }
    _, _ ->
      Continue(notice(
        state,
        handle_frame(kernel_frame.Frame(..frame, body: done), state),
      ))
  }
}

fn answer_wedged(note: String, state: State) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      let ran = case dict.get(state.started, active.id) {
        Ok(entry) -> seconds(state.clock.now() - entry.at)
        Error(Nil) -> 0.0
      }
      process.send(
        active.reply,
        Ok(done_json(active.id, cell_status.Interrupted, ran, note)),
      )
      State(..state, active: None)
    }
    None -> state
  }
}

/// A cell ended here, as the wake names it.
type Ended {
  Ended(
    id: String,
    status: CellStatus,
    ran: Float,
    summary: String,
    why: String,
  )
}

/// Backgrounded cells get their result in the journal and then the wake the
/// kernel would have sent, off the driver: the host may answer slowly, and
/// the kernel's end need not wait for it.
fn journal_wedged(note: String, state: State) -> Nil {
  use <- bool.guard(when: dict.is_empty(state.running), return: Nil)
  let now = state.clock.now()
  let cells =
    dict.to_list(state.running)
    |> list.map(fn(entry) {
      let #(id, cell) = entry
      Ended(
        id,
        cell_status.Interrupted,
        seconds(now - cell.at),
        cell.summary,
        note,
      )
    })
  let host = state.host
  process.spawn_unlinked(fn() {
    list.each(cells, fn(cell) {
      host_call(
        host,
        "cells.finish",
        dynamic.properties([
          #(dynamic.string("id"), dynamic.string(cell.id)),
          #(
            dynamic.string("outcome"),
            done_map(cell.id, cell.status, cell.ran, note),
          ),
        ]),
      )
    })
    announce(host, cells)
  })
  Nil
}

/// The wake `albedo_cells.announce_cells` sends, for cells ended here. A
/// busy session is asked again every two seconds, as the kernel asks.
fn announce(host: fn(String, Dynamic) -> String, cells: List(Ended)) -> Nil {
  case cells {
    [] -> Nil
    _ -> announce_tries(host, cells, 150)
  }
}

fn announce_tries(
  host: fn(String, Dynamic) -> String,
  cells: List(Ended),
  tries: Int,
) -> Nil {
  use <- bool.guard(tries <= 0, Nil)
  let display =
    list.map(cells, fn(cell) {
      "cell finished (status="
      <> cell_status.wire_name(cell.status)
      <> ", ran "
      <> one_decimal(cell.ran)
      <> "s): "
      <> cell.summary
    })
    |> string.join("\n")
  let listed =
    list.map(cells, fn(cell) {
      cell.id
      <> ": status="
      <> cell_status.wire_name(cell.status)
      <> ", ran "
      <> one_decimal(cell.ran)
      <> "s"
      <> case cell.why {
        "" -> ""
        why -> " " <> why
      }
    })
    |> string.join("; ")
  let args =
    dynamic.properties([
      #(dynamic.string("display"), dynamic.string(display)),
      #(
        dynamic.string("text"),
        dynamic.string(
          "<system-note>background python cells finished: "
          <> listed
          <> ". output.read(id) reads the output and await cells.info(id) reads the status; "
          <> "continue for as many cells as you need, and when you are finished, reply or call await end_turn() to go idle without user-facing output.</system-note>",
        ),
      ),
    ])
  let busy = {
    use ok <- decode.field("ok", decode.bool)
    use code <- decode.field("code", decode.string)
    decode.success(!ok && code == "busy")
  }
  case json.parse(host_call(host, "cells.completed", args), busy) {
    Ok(True) -> {
      process.sleep(2000)
      announce_tries(host, cells, tries - 1)
    }
    _ -> Nil
  }
}

fn done_map(
  id: String,
  status: CellStatus,
  ran: Float,
  note: String,
) -> Dynamic {
  dynamic.properties([
    #(dynamic.string("type"), dynamic.string("done")),
    #(dynamic.string("id"), dynamic.string(id)),
    #(dynamic.string("status"), dynamic.string(cell_status.wire_name(status))),
    #(dynamic.string("duration"), dynamic.float(ran)),
    #(dynamic.string("output"), dynamic.string(note)),
    #(dynamic.string("value"), dynamic.string("")),
    #(dynamic.string("truncated"), dynamic.bool(False)),
    #(dynamic.string("images"), dynamic.list([])),
  ])
}

/// The done frame the driver answers for a cell the kernel could not.
fn done_json(
  id: String,
  status: CellStatus,
  ran: Float,
  note: String,
) -> String {
  encode_dynamic(done_map(id, status, ran, note))
}

fn seconds(milliseconds: Int) -> Float {
  int.to_float(milliseconds) /. 1000.0
}

fn probe_detail(state: State) -> ProbeDetail {
  ProbeDetail(
    misses: state.probe_misses,
    silent_ms: silent_ms(state),
    cpu_ms: wedge.cpu_used(state.probe_cpu, sample(state)),
    cells: state.cells,
    running: dict.keys(state.running),
  )
}

fn wedged_note(why: Why, state: State) -> String {
  case why {
    Idle(verdict) -> wedge.idle_note(verdict, silent_ms(state))
    Deadline(id) -> {
      let timeout = case
        dict.get(state.running, id),
        dict.get(state.started, id)
      {
        Ok(cell), _ -> Some(cell.timeout)
        _, Ok(entry) -> Some(entry.timeout)
        _, _ -> None
      }
      wedge.deadline_note(id, timeout, state.unresponsive)
    }
  }
}

/// A local kernel's process, from /proc on Linux and ps elsewhere.
fn sample(state: State) -> process_probe.Sample {
  case state.remote, local_pid(state) {
    None, Some(pid) -> state.clock.sample(pid)
    _, _ -> process_probe.Unsampled
  }
}

fn remove_stop_caller(caller: Monitor, state: State) -> Result(State, Nil) {
  let #(stopping, found) =
    dict.fold(state.stopping, #(dict.new(), False), fn(acc, id, waiters) {
      let #(kept, found) = acc
      let #(removed, keep) =
        list.partition(waiters, fn(waiter) { waiter.caller == caller })
      list.each(removed, fn(waiter) {
        let _cancelled = process.cancel_timer(waiter.timer)
        Nil
      })
      let kept = case keep {
        [] -> kept
        _ -> dict.insert(kept, id, keep)
      }
      #(kept, found || removed != [])
    })
  case found {
    True -> Ok(State(..state, stopping:))
    False -> Error(Nil)
  }
}

// ---- the session link ----
// The durable outbox and host-call ledger. Call claims and outbound frame and
// reply persistence propagate failures, so callers never execute or transmit
// under a false durable-write assumption.

/// Runs a link callback while its store's owner lives. A callback that
/// raises is logged and counts as unavailable.
fn guarded(state: State, run: fn() -> a) -> Result(a, Nil) {
  use <- bool.guard(when: !process.is_alive(state.owner), return: Error(Nil))
  case albedo_protect.attempt(run) {
    Ok(value) -> Ok(value)
    Error(reason) -> {
      native.log(KernelLink(reason))
      Error(Nil)
    }
  }
}

fn link_persist(
  state: State,
  seq: Int,
  frame: String,
  cell: Option(#(String, String)),
) -> Result(Nil, String) {
  link_result(
    guarded(state, fn() {
      state.link.persist(seq, frame, undropped(state), cell)
    }),
  )
}

fn link_number(state: State, seq: Int) -> Result(Nil, String) {
  link_result(guarded(state, fn() { state.link.number(seq) }))
}

fn link_reply(
  state: State,
  id: String,
  seq: Int,
  frame: String,
) -> Result(Nil, String) {
  link_result(
    guarded(state, fn() { state.link.reply(id, seq, frame, undropped(state)) }),
  )
}

fn link_result(outcome: Result(Result(a, String), Nil)) -> Result(a, String) {
  case outcome {
    Ok(result) -> result
    Error(Nil) -> Error("kernel ledger is unavailable")
  }
}

fn persistence_error(reason: String) -> String {
  case reason {
    "" -> "kernel ledger persistence failed"
    _ -> "kernel ledger persistence failed: " <> reason
  }
}

fn link_ack(state: State, upto: Int) -> Result(Nil, Nil) {
  guarded(state, fn() { state.link.ack(upto) })
}

fn link_call(state: State, id: String) -> link.CallState {
  guarded(state, fn() { state.link.call(id) })
  |> result.unwrap(link.Unavailable)
}

fn link_record(state: State, fields: Dynamic) -> Nil {
  let _recorded = guarded(state, fn() { state.link.record(fields) })
  Nil
}

fn link_forget(state: State) -> Result(Result(Nil, String), Nil) {
  guarded(state, state.link.forget)
}

fn link_own(state: State, groups: String) -> Nil {
  let _owned = guarded(state, fn() { state.link.own(groups) })
  Nil
}

fn link_orphan(state: State) -> Result(Result(Nil, String), Nil) {
  guarded(state, state.link.orphan)
}

fn link_lose(state: State, reason: Option(String)) -> Nil {
  let _lost = guarded(state, fn() { state.link.lose(reason) })
  Nil
}

/// The acknowledgment the outbox has not applied yet, or 0.
fn undropped(state: State) -> Int {
  use <- bool.guard(when: state.kack <= state.kdropped, return: 0)
  state.kack
}

// ---- shutdown ----

/// Asks the kernel to clean up, waits, then ends whatever it left behind.
/// The job groups live in their own sessions, so the kernel's death never
/// reaps them.
fn shutdown(state: State, term: Int, kill: Int) -> Result(Nil, String) {
  shutdown_state(state, term, kill).0
}

fn shutdown_state(
  state: State,
  term: Int,
  kill: Int,
) -> #(Result(Nil, String), State, Dict(String, Proc)) {
  let asked = case state.conn {
    None -> state
    Some(_) -> request_shutdown(state)
  }
  let jobs = asked.groups
  let #(settled, shutdown_jobs) = case asked.exited || asked.conn == None {
    True -> #(asked, jobs)
    False ->
      await_exit(asked, albedo_clock.monotonic_ms() + shutdown_grace_ms, jobs)
  }
  // The leader exiting does not prove its group empty: plain subprocesses
  // from a cell inherit the kernel group and can outlive it.
  let kernel = case settled.target {
    None -> []
    Some(target) -> [supervision.target_spec("kernel", target)]
  }
  let targets = list.append(kernel, supervision.job_specs(settled.groups))
  let supervised = supervision.supervise(settled.remote, targets, term, kill)
  let result =
    reap_finish(
      record_lost(settled, supervised),
      supervision.verdict(supervised),
    )
  #(result, State(..settled, conn: None, exited: True), shutdown_jobs)
}

/// The shutdown request goes out even when the link cannot record it, as
/// when the owner whose store holds the link is gone. The kernel ends either
/// way and nothing replays a frame to it afterwards; unsent, its cleanup
/// callbacks never run and the stop waits out its whole grace for an exit
/// nobody asked for.
fn request_shutdown(state: State) -> State {
  let frame = wire.encode(wire.Shutdown)
  case send_encoded(frame, state, None) {
    // Nothing follows a shutdown to renumber it, so it goes out now even
    // to a kernel that has not greeted.
    Ok(sent) if !sent.greeted -> {
      write_envelope(sent, sent.out, frame)
      sent
    }
    Ok(sent) -> sent
    Error(#(_, kept)) -> {
      let seq = kept.out + 1
      write_envelope(kept, seq, frame)
      State(..kept, out: seq)
    }
  }
}

fn abandon(state: State) -> Nil {
  // Nothing said why the kernel goes: its owner ended, its connection
  // carried garbage, or its attach was refused. `record_lost` writes the line
  // for a kernel already found gone, so only the rest is logged here.
  case state.lost {
    True -> Nil
    False -> note_stop(state, None, restart_log.Unknown)
  }
  report(OwnerLost, shutdown(state, supervision.term_ms, supervision.kill_ms))
}

/// Keeps accepting ownership transfers while shutdown is in flight: a job
/// may finish spawning after the shutdown request was sent.
fn await_exit(
  state: State,
  deadline: Int,
  jobs: Dict(String, Proc),
) -> #(State, Dict(String, Proc)) {
  let known = dict.merge(jobs, state.groups)
  let now = albedo_clock.monotonic_ms()
  case now >= deadline {
    True -> #(state, known)
    False -> {
      let selector =
        process.new_selector() |> select_conn(state.conn, fn(event) { event })
      case process.selector_receive(selector, int.min(50, deadline - now)) {
        Ok(native.Exited(_)) -> #(State(..state, conn: None), known)
        Ok(native.Data(data)) ->
          case read_wire(data, state) {
            WFrame(frame, next) ->
              await_exit(track(frame, next), deadline, known)
            WHello(_, next)
            | WPong(_, next)
            | WRefused(_, next)
            | WSkip(next) -> await_exit(next, deadline, known)
            WInvalid -> await_exit(state, deadline, known)
          }
        _ -> await_exit(state, deadline, known)
      }
    }
  }
}

/// A boot that failed before the kernel declared itself ends the bridge and
/// removes the run directory, which a kernel that did start notices and
/// leaves. One that did declare itself is supervised like any shutdown.
fn reap_start(state: State) -> Nil {
  // The bridge is always this machine's process, even when it is an ssh
  // client and the kernel runs elsewhere.
  let bridge = case state.conn {
    Some(Bridge(port)) ->
      case native.os_pid(port) {
        Some(pid) -> [supervision.Target("bridge", Some(pid), None, None)]
        None -> []
      }
    _ -> []
  }
  let kernel = case state.target {
    None -> []
    Some(target) -> [supervision.target_spec("kernel", target)]
  }
  let local =
    supervision.verdict(supervision.supervise(
      None,
      bridge,
      supervision.term_ms,
      supervision.kill_ms,
    ))
  let supervised =
    supervision.supervise(
      state.remote,
      list.append(kernel, supervision.job_specs(state.groups)),
      supervision.term_ms,
      supervision.kill_ms,
    )
  let owned = supervision.verdict(supervised)
  let result = case local {
    Ok(Nil) -> owned
    _ -> local
  }
  report(StartupReaped, reap_finish(record_lost(state, supervised), result))
}

/// One line in the daemon log for a kernel that stopped or was replaced.
/// `new` is the kernel that takes its place; None for a stop with no
/// replacement, such as a release an idle sweep made.
fn note_stop(
  state: State,
  new: Option(String),
  cause: restart_log.Cause,
) -> Nil {
  restart_log.log(line_for(state, new, cause))
}

fn line_for(
  state: State,
  new: Option(String),
  cause: restart_log.Cause,
) -> String {
  restart_log.describe(
    state.session,
    Some(state.kernel),
    new,
    cause,
    uptime_ms(state),
  )
}

fn uptime_ms(state: State) -> Option(Int) {
  case state.opened_at {
    Some(opened) -> Some(state.clock.now() - opened)
    None -> None
  }
}

/// A kernel found gone keeps, in the link, the jobs that ended with it. A
/// group the stop had to signal was still running when the kernel died.
/// Test supports drive this directly.
pub fn record_lost(state: State, supervised: Supervised) -> State {
  case state.lost, supervised {
    True, supervision.Answered(verdicts) -> {
      let signaled =
        list.filter_map(verdicts, signaled_job(state.groups, _))
        |> dict.from_list
      let state = owns(state, signaled)
      let note = death_note(state)
      link_lose(state, note)
      gone_line(state, note)
      state
    }
    True, _ -> {
      let note = death_note(state)
      link_lose(state, note)
      gone_line(state, note)
      state
    }
    False, _ -> state
  }
}

fn signaled_job(
  groups: Dict(String, Proc),
  verdict: Dynamic,
) -> Result(#(String, Proc), Nil) {
  let shape = {
    use label <- decode.field("label", decode.string)
    use signals <- decode.field("signals", decode.list(decode.dynamic))
    decode.success(#(label, signals))
  }
  case decode.run(verdict, shape) {
    Ok(#("job " <> id, [_, ..])) ->
      dict.get(groups, id) |> result.map(fn(group) { #(id, group) })
    _ -> Error(Nil)
  }
}

/// The kernel was found gone rather than stopped: the exit status or the
/// signal its own log names explains it.
fn gone_line(state: State, note: Option(String)) -> Nil {
  note_stop(state, None, restart_log.cause_of_death(state.exit_status, note))
}

/// The kernel is gone for good: its durable link and run directory go too.
fn reap_finish(
  state: State,
  result: Result(Nil, String),
) -> Result(Nil, String) {
  conn_close(state.conn)
  case result {
    Ok(Nil) ->
      case link_forget(state) {
        Ok(Ok(Nil)) -> {
          supervision.remove_run_dir(state.remote, state.run_dir)
          Ok(Nil)
        }
        Ok(Error(reason)) ->
          Error("kernel ownership cleanup failed: " <> reason)
        Error(Nil) -> Error("kernel ownership cleanup was not confirmed")
      }
    _ -> result
  }
}

/// A failure with no caller to answer goes to the log. A clean outcome is
/// silent.
fn report(event: fn(String) -> LogEvent, outcome: Result(Nil, String)) -> Nil {
  case outcome {
    Ok(Nil) -> Nil
    Error(reason) -> native.log(event(reason))
  }
}

// ---- connections ----

fn conn_dynamic(conn: Conn) -> Dynamic {
  case conn {
    Bridge(port) -> native.port_to_dynamic(port)
    Relay(pid) -> to_dynamic(pid)
  }
}

fn conn_send(conn: Conn, data: bytes_tree.BytesTree) -> Nil {
  case conn {
    Bridge(port) -> native.command(port, data)
    Relay(relay) ->
      process.send(launch.commands(relay, process.self()), launch.Command(data))
  }
}

fn conn_close(conn: Option(Conn)) -> Nil {
  case conn {
    None -> Nil
    Some(Bridge(port)) -> native.close(port)
    Some(Relay(relay)) ->
      process.send(launch.commands(relay, process.self()), launch.Close)
  }
}

fn monitor_subject(reply: Subject(a)) -> Monitor {
  case process.subject_owner(reply) {
    Ok(pid) -> process.monitor(pid)
    Error(Nil) -> process.monitor(process.self())
  }
}

// ---- decoding helpers ----

fn field_dynamic(value: Dynamic, name: String) -> Option(Dynamic) {
  decode.run(value, decode.at([name], decode.dynamic)) |> option.from_result
}

fn field_string(value: Dynamic, name: String) -> Option(String) {
  decode.run(value, decode.at([name], decode.string)) |> option.from_result
}

fn field_true(value: Dynamic, name: String) -> Bool {
  decode.run(value, decode.at([name], decode.bool)) == Ok(True)
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [decode.map(decode.int, int.to_float)])
}

fn parse_background_cells(items: Option(Dynamic)) -> List(BackgroundCell) {
  let cell = {
    use id <- decode.field("id", decode.string)
    use command <- decode.field("command", decode.string)
    use started_at <- decode.optional_field("started_at", 0, start_time())
    decode.success(BackgroundCell(id, command, started_at))
  }
  listed(items, cell)
}

/// The remote jobs a "jobs" frame or a hello lists.
fn remote_jobs(items: Option(Dynamic)) -> List(RemoteJob) {
  let job = {
    use id <- decode.field("id", decode.string)
    use command <- decode.field("command", decode.string)
    use service <- decode.optional_field(
      "service",
      False,
      decode.one_of(decode.bool, [decode.success(False)]),
    )
    use cell <- decode.optional_field(
      "cell",
      None,
      decode.one_of(decode.map(decode.string, Some), [decode.success(None)]),
    )
    use started <- decode.optional_field("started", 0, start_time())
    decode.success(RemoteJob(id, command, service, cell, started))
  }
  listed(items, job)
}

/// The items of a list that decode, the others dropped.
fn listed(items: Option(Dynamic), item: decode.Decoder(a)) -> List(a) {
  case items {
    None -> []
    Some(items) ->
      decode.run(items, decode.list(decode.dynamic))
      |> result.unwrap([])
      |> list.filter_map(fn(value) {
        decode.run(value, item) |> result.replace_error(Nil)
      })
  }
}

fn start_time() -> decode.Decoder(Int) {
  decode.one_of(
    decode.int
      |> decode.then(fn(value) {
        case value >= 0 {
          True -> decode.success(value)
          False -> decode.success(0)
        }
      }),
    [decode.success(0)],
  )
}

fn none_atom() -> Dynamic {
  atom.to_dynamic(atom.create("none"))
}

fn one_decimal(value: Float) -> String {
  text.to_string(
    io_lib_format(charlist.from_string("~.1f"), [to_dynamic(value)]),
  )
  |> result.lazy_unwrap(fn() { float.to_string(value) })
}

/// A decoded frame back to JSON text.
fn encode_dynamic(value: Dynamic) -> String {
  albedo_json.encode(value)
}

fn split_once(data: BitArray, pattern: BitArray) -> List(BitArray) {
  binary_split(data, pattern)
}

/// The table `albedo_kernel_watch`, from kernel to the closure that tells
/// its watching session the kernel's facts changed.
fn watchers() -> Registry(Pid, fn() -> Nil) {
  registry.new(atom.create("albedo_kernel_watch"))
}

fn to_dynamic(value: a) -> Dynamic {
  term.to_dynamic(value)
}

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "maps", "without")
fn maps_without(keys: List(Dynamic), map: Dynamic) -> Dynamic

@external(erlang, "maps", "put")
fn maps_put(key: Dynamic, value: Dynamic, map: Dynamic) -> Dynamic

@external(erlang, "io_lib", "format")
fn io_lib_format(format: Charlist, args: List(Dynamic)) -> Dynamic

@external(erlang, "binary", "split")
fn binary_split(data: BitArray, pattern: BitArray) -> List(BitArray)

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(Atom)) -> Table

@external(erlang, "ets", "insert")
fn ets_insert(table: Table, entry: #(Key, Published)) -> Bool

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Table, key: Key) -> List(#(Key, Published))
