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
import albedo/kernel/driver_codec
import albedo/kernel/driver_probes
import albedo/kernel/driver_shutdown
import albedo/kernel/driver_startup
import albedo/kernel/driver_wire
import albedo/kernel/frame as kernel_frame
import albedo/kernel/link
import albedo/kernel/native
import albedo/kernel/process_probe
import albedo/kernel/recovery
import albedo/kernel/restart_log
import albedo/kernel/spare.{type Spare}
import albedo/kernel/supervision.{type Proc, type Remote, type Supervised}
import albedo/kernel/wedge
import albedo/kernel/wire
import albedo_clock
import albedo_process
import albedo_process/local
import albedo_process/registry.{type Registry}
import albedo_protect
import albedo_sdk/kernel.{type Job} as sdk_kernel
import albedo_sdk/release_operations
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub const protocol = 1

/// A kernel that ignored shutdown gets less patience.
const escalate_term_ms = 200

const escalate_kill_ms = 500

/// A kernel frame is acknowledged within this.
const ack_delay_ms = 100

/// The bridge's exit status when no kernel is there.
const gone_status = 3

/// Give up waiting for remote job stop confirmation.
const remote_stop_timeout_ms = 15_000

/// Give up waiting for the kernel to answer a job list or read.
const ask_timeout_ms = 10_000

/// A cell claim holds the opening of a turn, so a kernel too slow to answer
/// (native code holding its GIL) leaves the call to the stand-in instead.
const claim_timeout_ms = 1000

const reattach_max_ms = 2000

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

/// The sequence must remain replayable until the driver answers the call.
pub type PendingCall {
  PendingCall(seq: Int, replayable: Bool, lease: release_operations.Lease)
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
    calls: Dict(String, PendingCall),
    failed_ack_limit: Option(Int),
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
    failed_ack_limit: None,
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
  KernelUnreachableAtAttach(kernel: String, reason: driver_startup.Trouble)
  KernelBusyAtAttach(kernel: String)
  KernelStartupFailed(kernel: String, error: Error)
  KernelRefusedAttach(reason: Dynamic)
  KernelUnreachable(kernel: String, orphan: Result(Result(Nil, String), Nil))
  BridgeFailed(reason: String)
  KernelSkew(kernel: String, found: Stale, protocol: Dynamic, bundle: Dynamic)
  KernelAnsweringAgain(
    kernel: String,
    verdict: wedge.Verdict,
    detail: driver_probes.ProbeDetail,
  )
  KernelUnresponsive(
    kernel: String,
    verdict: wedge.Verdict,
    detail: driver_probes.ProbeDetail,
  )
  KernelWedged(
    kernel: String,
    why: driver_probes.Why,
    detail: driver_probes.ProbeDetail,
  )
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

type Cause {
  MemoryCap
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
  call(kernel, Execute(_, id, data, timeout, save))
  |> result.unwrap(Error(Lost))
}

/// Last published live cells and jobs. Unknown never means idle.
pub fn live_work(kernel: Kernel) -> Result(Int, Nil) {
  published(kernel) |> result.try(fn(facts) { facts.live_work })
}

/// Whether the kernel holds more than its memory cap: the session recycles
/// such a kernel when it rests, even where the pool would keep it resident.
pub fn bloated(kernel: Kernel) -> Bool {
  published(kernel)
  |> result.map(fn(facts) { facts.bloated })
  |> result.unwrap(False)
}

/// Background jobs whose groups are still owned, plus running cells. Zero
/// when the kernel cannot answer.
pub fn job_count(kernel: Kernel) -> Int {
  published(kernel)
  |> result.map(fn(facts) { facts.job_count })
  |> result.lazy_unwrap(fn() { call(kernel, JobCount) |> result.unwrap(0) })
}

pub fn stop_job(kernel: Kernel, id: String) -> Result(Nil, StopError) {
  call(kernel, StopJob(_, id))
  |> result.unwrap(Error(StopFailed("lost")))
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
  call(kernel, Event(_, id, name, payload))
  |> result.unwrap(Error("lost"))
}

fn ask(
  kernel: Kernel,
  question: wire.Question,
  within: Within,
) -> Result(String, String) {
  call(kernel, Ask(_, question, within))
  |> result.unwrap(Error("lost"))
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
  call(kernel, Stop)
  |> result.unwrap(Error("kernel lost before its processes could be supervised"))
}

/// Supervises the recorded identities directly, without attaching, staging a
/// bundle, executing a host call, or starting a replacement namespace.
pub fn stop_jobs(kernel: Kernel) -> Result(List(String), String) {
  call(kernel, StopJobs)
  |> result.unwrap(Error("lost"))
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

/// The kernel's instance id, read from the facts its driver last published:
/// no call, so a wedged or halted driver cannot block a caller that is only
/// naming it in the log.
pub fn instance(kernel: Kernel) -> Option(String) {
  published(kernel)
  |> result.map(fn(facts) { facts.observation.instance_id })
  |> option.from_result
}

/// Whether the kernel was told to end and can no longer serve. A stop that
/// could not confirm every process keeps its driver, owning what survived,
/// so that another stop can finish the job.
pub fn stopped(kernel: Kernel) -> Bool {
  published(kernel)
  |> result.map(fn(facts) { facts.exited })
  |> result.unwrap(False)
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
    Error(Nil) -> observe_with_timeout(kernel)
  }
}

fn observe_with_timeout(kernel: Kernel) -> Result(Observation, Nil) {
  let reply = process.new_subject()
  let monitor = process.monitor(kernel)
  process.send(requests(kernel), Observe(reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let outcome =
    process.selector_receive(selector, 1000) |> result.unwrap(Error(Nil))
  process.demonitor_process(monitor)
  outcome
}

/// The kernel's own process id, as it declared it. A remote kernel's pid
/// means nothing to this machine.
pub fn os_pid(kernel: Kernel) -> Result(Int, Nil) {
  let found =
    published(kernel)
    |> result.map(fn(facts) { facts.os_pid })
    |> result.lazy_unwrap(fn() {
      call(kernel, OsPid) |> result.unwrap(Error(Nil))
    })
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
    Ok(Ok(answer)) -> {
      use <- bool.guard(
        when: driver_codec.configure_hooks_ok(answer),
        return: Ok(Nil),
      )
      Error(Unavailable("kernel hook scope changed during attachment"))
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
  call(kernel, Rebind(_, host)) |> result.replace_error(Lost)
}

/// Supervises a recorded kernel and its groups directly, then removes its
/// run directory.
pub fn stop_recorded(
  record: link.Record,
  remote: Option(Remote),
) -> Result(Nil, String) {
  driver_shutdown.stop_recorded(record, remote)
}

pub fn start_spare(owner: Pid, modules: List(String)) -> Result(Spare, Error) {
  spare.start(owner, modules, driver_shutdown.cleanup_spare)
  |> result.map_error(Unavailable)
}

pub fn stop_spare(spare: Spare) -> Result(Nil, String) {
  spare.stop(spare)
}

pub fn spare_current(spare: Spare) -> Bool {
  spare.current(spare)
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

fn background_cell_items(
  state: State,
) -> List(driver_codec.BackgroundCellItem) {
  let from_kernel =
    list.map(state.background_cells, fn(cell) {
      driver_codec.BackgroundCellItem(cell.id, cell.command, cell.started_at)
    })
  let running =
    dict.to_list(state.running)
    |> list.map(fn(entry) {
      driver_codec.RunningCellSummary(
        entry.0,
        entry.1.title,
        entry.1.started_at,
      )
    })
  driver_codec.background_cells(from_kernel, running)
}

fn remote_job_items(jobs: List(RemoteJob)) -> List(driver_codec.RemoteJobItem) {
  list.map(jobs, fn(job) {
    driver_codec.RemoteJobItem(
      job.id,
      job.command,
      job.service,
      job.cell,
      job.started,
    )
  })
}

fn observation_value(state: State) -> Observation {
  let summary =
    driver_codec.observation_summary(
      state.groups,
      state.external,
      state.awaited_external,
      remote_job_items(state.external_jobs),
      background_cell_items(state),
    )
  Observation(
    instance_id: state.kernel,
    build: state.kernel_bundle,
    linked: option.is_some(state.conn) && state.greeted && !state.busy,
    stale: state.stale,
    live_job_count: summary.live_job_count,
    job_ids: summary.job_ids,
    running_jobs: summary.running_jobs,
    awaited_remote_jobs: summary.awaited_remote_jobs,
    busy: state.busy,
  )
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
  driver_codec.to_dynamic(#(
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
      expected_bundle: driver_startup.expected_bundle(
        boot.remote,
        boot.fresh,
        boot.bridge,
      ),
    )
  let mode = case boot.fresh {
    True -> driver_startup.StartMode
    False -> driver_startup.AttachMode
  }
  case open_bridge(state, mode) {
    Ok(opened) ->
      driver_startup.run(
        opened,
        mode,
        driver_startup.startup_deadline(state.clock.now()),
        startup_hooks(reply),
      )
    Error(reason) -> process.send(reply, Error(Unavailable(reason)))
  }
}

fn open_bridge(
  state: State,
  mode: driver_startup.Mode,
) -> Result(State, String) {
  let ack = acknowledgeable(state)
  driver_startup.open_bridge(driver_startup.BridgeConfig(
    python: state.python,
    bridge: state.bridge,
    cwd: state.cwd,
    remote: state.remote,
    spare: state.spare,
    modules: state.modules,
    run_dir: state.run_dir,
    kernel: state.kernel,
    token: state.token,
    grace: state.grace,
    in_seq: ack,
    current_bundle: state.bundle,
    mode:,
    on_launch_identity: remember_launch,
  ))
  |> result.map(fn(opened) {
    State(
      ..state,
      conn: Some(from_transport(opened.transport)),
      bundle: opened.bundle,
      acked: ack,
      greeted: False,
      hello_by: state.clock.now() + opened.hello_by_offset_ms,
    )
  })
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
  let outcome = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  outcome
}

fn startup_tick_of(tick: Tick) -> driver_startup.StartupTick {
  case tick {
    LaunchIdentity(fields, reply) ->
      driver_startup.TickLaunchIdentity(fields, reply)
    HostReply(id, answer) -> driver_startup.TickHostReply(id, answer)
    FlushAck -> driver_startup.TickFlushAck
    _ -> driver_startup.TickOther
  }
}

fn startup_hooks(
  reply: Subject(Result(Kernel, Error)),
) -> driver_startup.StartupHooks(State) {
  driver_startup.StartupHooks(
    now: fn(state: State) { state.clock.now() },
    is_remote: fn(state: State) { option.is_some(state.remote) },
    is_greeted: fn(state: State) { state.greeted },
    hello_by: fn(state: State) { state.hello_by },
    cwd: fn(state: State) { state.cwd },
    stale: fn(state: State) { option.map(state.stale, to_skew) },
    is_gone: fn(state: State) {
      driver_startup.gone(state.remote, state.target)
    },
    select_conn: fn(selector, state: State) {
      select_conn(selector, state.conn, driver_startup.StartKernel)
    },
    select_ticks: fn(selector, wrap) {
      process.select_map(selector, ticks(process.self()), fn(tick) {
        wrap(startup_tick_of(tick))
      })
    },
    on_launch_identity: fn(state: State, fields) {
      let target = supervision.target_of(fields)
      driver_wire.link_record(
        link_handle(state),
        driver_codec.identity_fields(target, None),
      )
      State(..state, target: Some(target))
    },
    on_host_reply: fn(state: State, id, answer) {
      host_reply(id, answer, state)
    },
    on_flush_ack: flush_ack,
    on_data: startup_wire_outcome,
    on_exit_status: fn(state: State, status) {
      State(..state, conn: None, exit_status: Some(status))
    },
    on_ready: fn(state: State, frame) {
      State(..state, target: Some(supervision.target_of(frame.body)))
    },
    on_frame: fn(state: State, frame) { handle_frame(frame, state) },
    on_hello: fn(state: State, greeting) { hello(greeting, state) },
    on_keep_good: fn(state: State) {
      driver_startup.keep_good(
        state.remote,
        state.bridge,
        state.bundle,
        state.kernel_bundle,
      )
    },
    on_started: fn(state: State) { started(state, reply) },
    on_unreachable: fn(state: State, reason) {
      unreachable(state, reply, reason)
    },
    on_no_hello_at_attach: fn(state: State) { no_hello_at_attach(state, reply) },
    on_owner_down_attach: fn(state: State) {
      // The daemon is stopping: let the kernel be, as a detach would.
      conn_close(state.conn)
      process.send(
        reply,
        Error(Unavailable("kernel owner stopped during attach")),
      )
    },
    on_fail: fn(state: State, fail) {
      let error = case fail {
        driver_startup.FailLost -> Lost
        driver_startup.FailUnavailable(message) -> Unavailable(message)
      }
      startup_fail(state, reply, error)
    },
  )
}

fn startup_wire_outcome(
  state: State,
  data: BitArray,
) -> driver_startup.StartupDataOutcome(State) {
  case read_wire(data, state) {
    WFrame(frame, next) -> driver_startup.StartupFrame(frame, next)
    WHello(greeting, next) -> driver_startup.StartupHello(greeting, next)
    WRefused(_, next) -> driver_startup.StartupRefused(next)
    WSkip(next) | WPong(_, next) -> driver_startup.StartupSkip(next)
    WInvalid -> driver_startup.StartupInvalid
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
  reason: driver_startup.Trouble,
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
  case recovery.no_hello(driver_startup.held_up(state.target)) {
    recovery.ConfirmLoss -> startup_fail(state, reply, Lost)
    recovery.RetryConnection ->
      unreachable(state, reply, driver_startup.Stopped)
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
  let reported = case error {
    Unavailable(message) ->
      Unavailable(driver_startup.with_log_tail(
        state.remote,
        state.run_dir,
        message,
      ))
    _ -> error
  }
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
        restart_log.cause_of_death(
          state.exit_status,
          driver_codec.death_note(state.remote, state.run_dir),
        ),
      )
  }
  reap_start(State(..state, lost: error == Lost))
  process.send(reply, Error(reported))
}

// ---- the loop ----

/// Runs the driver loop in the calling process. Test supports start a
/// driver this way with a hand-built state.
pub fn serve(state: State) -> Nil {
  let table = option.lazy_unwrap(state.table, own_table)
  loop(State(..state, table: Some(table)))
}

fn select_conn(
  selector: process.Selector(message),
  conn: Option(Conn),
  mapping: fn(native.Event) -> message,
) -> process.Selector(message) {
  driver_wire.select_transport(
    selector,
    option.map(conn, to_transport),
    mapping,
  )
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
  use <- bool.guard(when: option.is_some(state.stale), return: state)
  publish_observation(State(..state, stale: Some(reason)))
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
      process.send(reply, Error(driver_wire.persistence_error(reason)))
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
  let #(is_claims, within_ms) = case within {
    Claims -> #(True, 0)
    Within(ms) -> #(False, ms)
  }
  case
    driver_wire.classify_ask(
      option.is_some(state.conn),
      is_claims,
      state.claims_by,
      state.clock.now(),
      within_ms,
    )
  {
    driver_wire.AskUnreachable -> {
      process.send(reply, Error("kernel is unreachable"))
      Continue(state)
    }
    driver_wire.AskRequeue(left) -> {
      process.send(requests(process.self()), Ask(reply, question, Within(left)))
      Continue(state)
    }
    driver_wire.AskClaimExpired -> {
      process.send(reply, Error("the recovery's claim deadline passed"))
      Continue(state)
    }
    driver_wire.AskNow(timeout) -> send_ask_now(reply, question, timeout, state)
  }
}

fn send_ask_now(
  reply: Subject(Result(String, String)),
  question: wire.Question,
  timeout: Int,
  state: State,
) -> Next {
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
      process.send(reply, Error(driver_wire.persistence_error(reason)))
      Continue(kept)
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
      process.send(reply, Ok(driver_shutdown.sorted_job_ids(jobs)))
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
      let answer = driver_shutdown.stop_local_job(state.remote, id, group)
      process.send(reply, result.map_error(answer, StopFailed))
      Continue(state)
    }
    Error(Nil) -> stop_non_local_job(reply, id, state)
  }
}

fn stop_non_local_job(
  reply: Subject(Result(Nil, StopError)),
  id: String,
  state: State,
) -> Next {
  let known =
    list.append(
      list.map(state.external_jobs, fn(job) { job.id }),
      list.map(background_cell_items(state), fn(cell) { cell.id }),
    )
  case
    driver_shutdown.classify_stop_non_local(
      known,
      id,
      option.is_some(state.conn),
    )
  {
    driver_shutdown.StopNotFound -> {
      process.send(reply, Error(JobNotFound))
      Continue(state)
    }
    driver_shutdown.StopUnreachable -> {
      process.send(reply, Error(StopFailed("kernel is unreachable")))
      Continue(state)
    }
    driver_shutdown.StopAskKernel -> stop_remote_job(reply, id, state)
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
  use <- bool.lazy_guard(when: option.is_some(state.active), return: fn() {
    process.send(reply, Error(Busy))
    Continue(state)
  })
  let cell = option.map(save, fn(source) { #(id, source) })
  case send_encoded(data, state, cell) {
    Ok(sent) -> {
      let tag = reference.new()
      let timer =
        state.clock.after(albedo_clock.delay_ms(timeout), CellDeadline(tag))
      let caller = driver_wire.monitor_subject(reply)
      let sent =
        State(..sent, active: Some(Active(reply, tag, timer, caller, id)))
      Continue(starting(id, data, timeout, sent))
    }
    Error(#(reason, kept)) -> {
      process.send(
        reply,
        Error(Unavailable(driver_wire.persistence_error(reason))),
      )
      Continue(kept)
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
      let waiter =
        StopWaiter(reply, tag, timer, driver_wire.monitor_subject(reply))
      let waiters = dict.get(sent.stopping, id) |> result.unwrap([])
      Continue(
        State(
          ..sent,
          stopping: dict.insert(sent.stopping, id, [waiter, ..waiters]),
        ),
      )
    }
    Error(#(reason, kept)) -> {
      process.send(
        reply,
        Error(StopFailed(driver_wire.persistence_error(reason))),
      )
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
  let active_tag = option.map(state.active, fn(active) { active.tag })
  case driver_probes.classify_cell_deadline(active_tag, tag, unreachable_now) {
    // Nobody can hear the cell right now. It keeps running. The
    // interrupt waits in the outbox (or the busy kernel's socket) and
    // its result is journaled when it arrives.
    driver_probes.DeadlineDetachAndInterrupt ->
      Continue(answer_detached(interrupt_active(state, wire.Deadline)))
    driver_probes.DeadlineInterrupt ->
      Continue(interrupt_active(state, wire.Deadline))
    driver_probes.DeadlineIgnore -> Continue(state)
  }
}

fn tick_cell_kill(tag: Reference, unreachable_now: Bool, state: State) -> Next {
  let active_info =
    option.map(state.active, fn(active) { #(active.tag, active.id) })
  case
    driver_probes.classify_cell_kill(
      active_info,
      tag,
      unreachable_now,
      option.is_some(state.unresponsive),
    )
  {
    driver_probes.KillDetach -> Continue(answer_detached(state))
    // The kernel could not even answer a probe: the caller is told why,
    // and what to expect, rather than that the kernel is lost.
    driver_probes.KillWedged(id) ->
      halted(wedged(driver_probes.Deadline(id), state))
    driver_probes.KillEscalate -> escalate_active_cell(state)
    driver_probes.KillIgnore -> Continue(state)
  }
}

fn escalate_active_cell(state: State) -> Next {
  case state.active {
    Some(active) -> {
      // A forced stop loses the execution. Its groups are supervised
      // before the caller is answered, so the kernel is gone by then.
      process.demonitor_process(active.caller)
      // The cell outlived its deadline and could not be interrupted: the
      // kernel goes with it, killed rather than shut down.
      note_stop(state, None, restart_log.Unresponsive)
      driver_shutdown.report(
        Escalated,
        shutdown(state, escalate_term_ms, escalate_kill_ms),
      )
      process.send(active.reply, Error(Lost))
      Halt
    }
    None -> Continue(state)
  }
}

fn tick_probe(state: State) -> Next {
  let probe = probe_state(State(..state, probe_armed: False))
  let ctx =
    driver_probes.ProbeContext(
      connected: option.is_some(state.conn),
      watched: driver_probes.watched(
        option.is_some(state.active),
        state.cells,
        !dict.is_empty(state.running),
        state.busy,
      ),
      remote: option.is_some(state.remote),
      unbounded: state.active == None && dict.is_empty(state.running),
      now: state.clock.now(),
      sample: fn() { sample(state) },
    )
  case driver_probes.probe_tick(probe, ctx) {
    driver_probes.ProbeReset(updated) | driver_probes.ProbeContinue(updated) ->
      Continue(notice(state, apply_probe(state, updated)))
    driver_probes.ProbeSend(frame, updated) -> {
      let next = apply_probe(state, updated)
      write(next, string_tree.from_string(frame))
      Continue(notice(state, next))
    }
    driver_probes.ProbeSynthesize(verdict, first, updated) -> {
      let next =
        log_if_first_unresponsive(first, verdict, apply_probe(state, updated))
      Continue(notice(state, synthesize_background(verdict, next)))
    }
    driver_probes.ProbeWedgedIdle(verdict, first, updated) -> {
      let next =
        log_if_first_unresponsive(first, verdict, apply_probe(state, updated))
      halted(wedged(driver_probes.Idle(verdict), next))
    }
  }
}

fn log_if_first_unresponsive(
  first: Bool,
  verdict: wedge.Verdict,
  state: State,
) -> State {
  use <- bool.guard(when: !first, return: state)
  native.log(KernelUnresponsive(state.kernel, verdict, probe_detail(state)))
  state
}

fn tick_backstop_kill(id: String, token: Reference, state: State) -> Next {
  let running_timer =
    dict.get(state.running, id)
    |> result.map(fn(cell) { cell.timer })
    |> option.from_result
  use <- bool.guard(
    when: !driver_probes.backstop_matches(running_timer, token),
    return: Continue(state),
  )
  halted(wedged(driver_probes.Deadline(id), state))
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
  case
    driver_shutdown.expire_stop_waiter(state.stopping, id, tag, fn(w) { w.tag })
  {
    Some(#(waiter, stopping)) -> {
      process.demonitor_process(waiter.caller)
      process.send(
        waiter.reply,
        Error(StopFailed(
          "Albedo could not confirm that the remote job stopped within 15 seconds. It may still be running. Check the job before starting the work again.",
        )),
      )
      Continue(State(..state, stopping:))
    }
    None -> Continue(state)
  }
}

fn kernel_event(event: native.Event, state: State) -> Next {
  case event {
    native.Data(data) -> handle_kernel_data(data, state)
    native.Eol(_) | native.NoEol(_) -> halted(abandon(state))
    native.Exited(status) ->
      bridge_lost(
        State(..state, exit_status: Some(status)),
        status == gone_status,
      )
    native.Closed | native.Other(_) -> Continue(state)
  }
}

fn handle_kernel_data(data: BitArray, state: State) -> Next {
  use <- bool.lazy_guard(
    when: bit_array.byte_size(data) > max_frame,
    return: fn() { halted(abandon(state)) },
  )
  handle_wire_data(data, state)
}

fn handle_wire_data(data: BitArray, state: State) -> Next {
  case read_wire(data, state) {
    WFrame(frame, next) -> handle_runtime_frame(frame, next)
    WHello(greeting, next) -> handle_runtime_hello(greeting, next)
    WPong(seq, next) -> Continue(probe_answered(seq, next))
    WRefused(reason, next) -> {
      native.log(KernelRefusedAttach(reason))
      halted(abandon(next))
    }
    WSkip(next) -> Continue(next)
    WInvalid -> halted(abandon(state))
  }
}

fn handle_runtime_frame(frame: kernel_frame.Frame, next: State) -> Next {
  use <- bool.lazy_guard(when: driver_codec.restarts(frame), return: fn() {
    restart(frame, next)
  })
  Continue(notice(next, handle_frame(frame, next)))
}

fn handle_runtime_hello(greeting: Dynamic, next: State) -> Next {
  case hello(greeting, next) {
    Ok(greeted) -> Continue(notice(next, greeted))
    Error(#(reason, kept)) -> {
      native.log(KernelLink(reason))
      conn_close(kept.conn)
      bridge_lost(kept, False)
    }
  }
}

fn caller_down(down: process.Down, state: State) -> Next {
  let is_active =
    option.map(state.active, fn(active) { active.caller == down.monitor })
    |> option.unwrap(False)
  use <- bool.lazy_guard(when: is_active, return: fn() {
    Continue(interrupt_active(state, wire.Cancelled))
  })
  case
    driver_shutdown.remove_stop_caller(
      state.stopping,
      down.monitor,
      fn(w) { w.caller },
      fn(w) { w.timer },
    )
  {
    Ok(stopping) -> Continue(State(..state, stopping:))
    // The owner, or anything else this driver watched: let the kernel
    // and its jobs go.
    Error(Nil) -> halted(abandon(state))
  }
}

// ---- connection loss and reattach ----

/// The connection went away. "Gone" from the bridge says the kernel is gone
/// too. Anything else is a dropped connection, and the kernel is attached
/// again.
fn bridge_lost(state: State, gone_reported: Bool) -> Next {
  use <- bool.lazy_guard(
    when: gone_reported && driver_startup.gone(state.remote, state.target),
    return: fn() {
      halted(
        abandon(notice(
          state,
          State(..state, conn: None, exited: True, lost: True),
        )),
      )
    },
  )
  let lost = lost_at(reattach_later(State(..state, conn: None, busy: False)))
  Continue(notice(state, lost))
}

/// Arms the one reattach timer. Only the message carrying the latest token
/// is acted on, so a timer armed for an earlier loss cannot spend a later
/// try.
fn reattach_later(state: State) -> State {
  let token = reference.new()
  let delay =
    recovery.backoff(driver_startup.place(state.remote), state.retries)
  let _timer =
    state.clock.after(albedo_clock.delay_ms(delay), ReattachTimer(token))
  State(..state, reattach: Some(token))
}

/// Remote grace starts once. Later connection failures cannot extend it.
fn lost_at(state: State) -> State {
  State(
    ..state,
    give_up: recovery.lost_at(
      driver_startup.place(state.remote),
      state.give_up,
      state.grace,
      state.clock.now(),
    ),
  )
}

fn reattach(state: State) -> Next {
  case
    recovery.reattach(
      driver_startup.place(state.remote),
      state.retries,
      state.give_up,
      state.clock.now(),
    )
  {
    recovery.Expire -> halted(expire(state))
    recovery.Orphan -> {
      native.log(KernelUnreachable(
        state.kernel,
        driver_wire.link_orphan(link_handle(state)),
      ))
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
  let _forgotten = driver_wire.link_forget(link_handle(release(state)))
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
  case open_bridge(state, driver_startup.AttachMode) {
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
  case recovery.no_hello(driver_startup.held_up(state.target)) {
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
  let input =
    driver_wire.WireInput(
      in_seq: state.in_seq,
      kack: state.kack,
      blobs: state.blobs,
      read_media: state.link.read_media,
    )
  case driver_wire.read_wire(data, input) {
    driver_wire.WFrame(frame, in_seq, kack, held) ->
      WFrame(frame, schedule_ack(State(..state, in_seq:, kack:, blobs: held)))
    driver_wire.WHello(greeting) -> WHello(greeting, state)
    driver_wire.WPong(seq) -> WPong(seq, state)
    driver_wire.WRefused(reason) -> WRefused(reason, state)
    driver_wire.WBridgeBundle(bundle) -> WSkip(State(..state, bundle:))
    driver_wire.WSkip(in_seq, kack, held, needs_ack) ->
      WSkip(maybe_schedule_ack(
        needs_ack,
        State(..state, in_seq:, kack:, blobs: held),
      ))
    driver_wire.WInvalid -> WInvalid
  }
}

fn maybe_schedule_ack(needs_ack: Bool, state: State) -> State {
  use <- bool.guard(when: !needs_ack, return: state)
  schedule_ack(state)
}

fn schedule_ack(state: State) -> State {
  use <- bool.guard(when: state.flush_armed, return: state)
  let _timer = state.clock.after(albedo_clock.delay_ms(ack_delay_ms), FlushAck)
  State(..state, flush_armed: True)
}

/// Reading a frame prevents duplicate delivery on this driver. Acknowledging
/// it also lets the kernel discard it across daemon restarts. A later frame
/// must never acknowledge past an unanswered call.
fn acknowledgeable(state: State) -> Int {
  let limit = option.unwrap(state.failed_ack_limit, state.in_seq)
  dict.fold(state.calls, limit, fn(ack, _, call) {
    int.min(ack, int.max(0, call.seq - 1))
  })
}

fn flush_ack(state: State) -> State {
  let ack = acknowledgeable(state)
  use <- bool.guard(
    when: ack <= state.acked,
    return: State(..state, flush_armed: False),
  )
  write(state, string_tree.from_string(wire.ack_frame(ack)))
  State(..state, acked: ack, flush_armed: False)
}

/// A (re)attach answered: drop what the kernel already has, resend the
/// rest, and take its word for its identity and the jobs it still owns.
fn hello(greeting: Dynamic, state: State) -> Result(State, #(String, State)) {
  let kack = driver_wire.acknowledged(wire.ack_of(greeting), state.kack)
  let acked = skew(greeting, State(..state, kack:))
  let protocol_stale = acked.stale == Some(Protocol)
  // A record an older daemon wrote did not count replies to replayable
  // calls, so its last seq can lag what the kernel has seen. Numbering on
  // from it would make the kernel drop the next frames as repeats, both
  // those numbered from it before this hello and those after.
  use new_out <- result.try(
    driver_wire.renumber_unsent(
      protocol_stale,
      acked.unsent,
      acked.kack,
      acked.out,
      link_handle(acked),
    )
    |> result.map_error(fn(reason) { #(reason, State(..state, greeted: False)) }),
  )
  let state =
    State(
      ..acked,
      out: int.max(new_out, acked.kack),
      unsent: None,
      greeted: False,
    )
  use _ <- result.try(
    driver_wire.replay_outbox(
      protocol_stale,
      state.out,
      state.kack,
      link_handle(state),
      fn(seq, frame) {
        write_envelope(state, seq, acknowledgeable(state), frame)
      },
    )
    |> result.map_error(fn(reason) { #(reason, state) }),
  )
  // A kernel that greets can run Python: a probe it owed is forgiven.
  let state =
    apply_probe(
      State(
        ..state,
        retries: 0,
        give_up: None,
        greeted: True,
        busy: False,
        kernel_bundle: driver_codec.field_string(greeting, "bundle"),
      ),
      driver_probes.probe_reset(probe_state(state)),
    )
  Ok(apply_hello_facts(driver_wire.parse_hello_facts(greeting), state))
}

fn apply_hello_facts(facts: driver_wire.HelloFacts, state: State) -> State {
  driver_wire.link_record(
    link_handle(state),
    driver_codec.identity_fields(facts.target, Some(facts.epoch)),
  )
  let tracked =
    list.fold(
      facts.jobs,
      State(
        ..state,
        target: Some(facts.target),
        hook_scope_epoch: facts.hook_scope_epoch,
        quiescent: facts.quiescent,
        bloated: facts.bloated,
      ),
      fn(acc, job) { track(job, acc) },
    )
  let background =
    list.map(facts.background_cells, fn(cell) {
      BackgroundCell(cell.id, cell.command, cell.started_at)
    })
  case facts.external_update {
    Some(#(external, awaited, items)) ->
      State(
        ..tracked,
        external:,
        awaited_external: awaited,
        external_jobs: list.map(items, from_remote_job_item),
        cells: facts.cells,
        background_cells: background,
      )
    None -> State(..tracked, cells: facts.cells, background_cells: background)
  }
}

fn from_remote_job_item(job: driver_codec.RemoteJobItem) -> RemoteJob {
  RemoteJob(job.id, job.command, job.service, job.cell, job.started)
}

fn to_skew(stale: Stale) -> driver_wire.Skew {
  case stale {
    Bundle -> driver_wire.SkewBundle
    Modules -> driver_wire.SkewModules
    Protocol -> driver_wire.SkewProtocol
  }
}

fn from_skew(skew: driver_wire.Skew) -> Stale {
  case skew {
    driver_wire.SkewBundle -> Bundle
    driver_wire.SkewModules -> Modules
    driver_wire.SkewProtocol -> Protocol
  }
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
  driver_wire.skew_of(protocol, declared_protocol, bundle, expected)
  |> option.map(from_skew)
}

/// A kernel found stale for `found` after `previous`: another protocol is
/// never forgotten, since only its frozen frames work.
pub fn restale(previous: Option(Stale), found: Stale) -> Stale {
  driver_wire.restale(option.map(previous, to_skew), to_skew(found))
  |> from_skew
}

fn skew(greeting: Dynamic, state: State) -> State {
  let stale =
    driver_wire.check_skew(
      protocol,
      greeting,
      state.expected_bundle,
      state.bundle,
      option.map(state.stale, to_skew),
      fn(found, proto, bundle) {
        native.log(KernelSkew(state.kernel, from_skew(found), proto, bundle))
      },
    )
    |> option.map(from_skew)
  State(..state, stale:)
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
  status: Option(CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  let active_id = option.map(state.active, fn(active) { active.id })
  case driver_codec.classify_done(active_id, id) {
    driver_codec.MatchActive -> answer_active_done(id, status, frame, state)
    driver_codec.DetachedDone -> journal_detached_done(id, status, frame, state)
    driver_codec.OtherDone -> track(received, state)
  }
}

fn answer_active_done(
  id: String,
  status: Option(CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Ok(driver_codec.encode_dynamic(frame)))
      ended(id, status, State(..state, active: None))
    }
    None -> state
  }
}

fn journal_detached_done(
  id: String,
  status: Option(CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  let synthesized_summary = case dict.get(state.running, id) {
    Ok(Running(synthesized: True, summary:, ..)) -> Some(summary)
    _ -> None
  }
  driver_codec.journal_detached_done(
    state.host,
    id,
    status,
    frame,
    synthesized_summary,
    process.sleep,
  )
  ended(id, status, state)
}

fn handle_cells_frame(
  received: kernel_frame.Frame,
  frame: Dynamic,
  state: State,
) -> State {
  case driver_codec.decode_cells_frame(frame) {
    Some(update) -> {
      // No live cell means every backgrounded one ended, however it
      // reported it.
      let running = case update.reset {
        True -> dict.new()
        False -> state.running
      }
      let background =
        list.map(update.background, fn(cell) {
          BackgroundCell(cell.id, cell.command, cell.started_at)
        })
      State(
        ..state,
        cells: update.live,
        running:,
        background_cells: background,
        quiescent: update.quiescent,
        bloated: update.bloated,
      )
    }
    None -> track(received, state)
  }
}

fn receive_host_call(id: String, frame: Dynamic, state: State) -> State {
  let state = case driver_codec.finished_call_id(frame) {
    Some(finished) ->
      State(..state, running: dict.delete(state.running, finished))
    None -> state
  }
  case
    driver_wire.classify_host_call(
      dict.has_key(state.calls, id),
      id,
      frame,
      link_handle(state),
    )
  {
    driver_wire.IgnoreHostCall -> state
    driver_wire.RunHostCall(method, args, replayable) ->
      start_host_call(state, id, method, args, replayable)
    driver_wire.FailHostCall(code, message) ->
      host_reply(id, wire.failed_reply(code, message), state)
  }
}

fn start_host_call(
  state: State,
  id: String,
  method: String,
  args: Dynamic,
  replayable: Bool,
) -> State {
  case release_operations.acquire("host-call") {
    Error(_) ->
      host_reply(
        id,
        wire.failed_reply("unavailable", "release operation admission closed"),
        state,
      )
    Ok(lease) -> {
      let parent = ticks(process.self())
      let host = state.host
      // The driver retains ownership until the reply is durably recorded.
      process.spawn_unlinked(fn() {
        let reply =
          release_operations.with_parent(lease, fn() {
            driver_codec.host_call(host, method, args)
          })
        process.send(parent, HostReply(id, reply))
      })
      let call = PendingCall(state.in_seq, replayable, lease)
      State(..state, calls: dict.insert(state.calls, id, call))
    }
  }
}

fn receive_job_counts(received: kernel_frame.Frame, state: State) -> State {
  case driver_codec.decode_job_counts(received.body) {
    driver_codec.JobCounts(external, awaited, items) ->
      State(
        ..state,
        external:,
        awaited_external: awaited,
        external_jobs: list.map(items, from_remote_job_item),
      )
    driver_codec.ExternalOnly(external) -> State(..state, external:)
    driver_codec.IgnoreJobCounts -> track(received, state)
  }
}

/// Answers a host call through the outbox. Test supports drive this
/// directly.
pub fn host_reply(id: String, reply: String, state: State) -> State {
  let call = dict.get(state.calls, id) |> option.from_result
  let replayable = option.map(call, fn(pending) { pending.replayable })
  let state = State(..state, calls: dict.delete(state.calls, id))
  case
    driver_wire.persist_host_reply(
      link_handle(state),
      state.out,
      replayable,
      state.greeted,
      id,
      reply,
    )
  {
    Ok(#(seq, frame)) -> {
      case call {
        Some(pending) ->
          release_operations.finish(
            pending.lease,
            driver_codec.configure_hooks_ok(reply),
          )
        None -> Nil
      }
      // The reply and the acknowledgment that releases it travel together.
      let state = deliver(state, seq, frame)
      State(..state, out: seq, kdropped: state.kack)
    }
    Error(_) -> {
      case call {
        Some(pending) -> release_operations.finish(pending.lease, False)
        None -> Nil
      }
      // Without a saved reply, a restarted daemon needs the original call.
      let seq =
        option.map(call, fn(pending) { pending.seq })
        |> option.unwrap(state.in_seq)
      let limit =
        int.min(option.unwrap(state.failed_ack_limit, seq), int.max(0, seq - 1))
      State(..state, failed_ack_limit: Some(limit))
    }
  }
}

/// Job ownership bookkeeping shared by the loop and the startup and shutdown
/// drains: a started job's group is recorded, and a job proven gone releases
/// its group.
fn track(received: kernel_frame.Frame, state: State) -> State {
  case driver_codec.decode_track(received, state.clock.wall()) {
    driver_codec.AddGroup(id, group) ->
      owns(state, dict.insert(state.groups, id, group))
    driver_codec.RemoveGroup(id) -> owns(state, dict.delete(state.groups, id))
    driver_codec.LogJobCleanupFailed(id, cleanup) -> {
      native.log(JobCleanupFailed(id, cleanup))
      state
    }
    driver_codec.LogKernelCleanupFailed(failures) -> {
      native.log(KernelCleanupFailed(failures))
      state
    }
    driver_codec.NoTrack -> state
  }
}

fn handle_job_stop_frame(id: String, frame: Dynamic, state: State) -> State {
  case dict.get(state.stopping, id) {
    Error(Nil) -> state
    Ok(waiters) -> {
      let answer = case driver_codec.decode_job_stop_answer(frame) {
        driver_codec.JobStopped -> Ok(Nil)
        driver_codec.JobNotFoundAnswer -> Error(JobNotFound)
        driver_codec.JobStopFailed(reason) -> Error(StopFailed(reason))
      }
      list.each(waiters, fn(waiter) {
        let _cancelled = process.cancel_timer(waiter.timer)
        process.demonitor_process(waiter.caller)
        process.send(waiter.reply, answer)
      })
      State(..state, stopping: dict.delete(state.stopping, id))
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
      driver_codec.record_late_claim(state.host, ask, frame)
      state
    }
    Ok(asker) -> {
      let _cancelled = process.cancel_timer(asker.timer)
      let answer =
        driver_codec.maps_without(
          [dynamic.string("type"), dynamic.string("id")],
          frame,
        )
      process.send(asker.reply, Ok(driver_codec.encode_dynamic(answer)))
      State(..state, asking: dict.delete(state.asking, rid))
    }
  }
}

/// The groups are recorded as they change, so a daemon that finds the
/// kernel dead after a restart can still end them.
fn owns(state: State, groups: Dict(String, Proc)) -> State {
  use <- bool.guard(when: groups == state.groups, return: state)
  driver_wire.link_own(link_handle(state), supervision.groups_json(groups))
  State(..state, groups:)
}

/// The newest 100 job and trace frames, what `events` hands out.
fn journal(frame: Dynamic, state: State) -> State {
  State(..state, events: driver_codec.journal_frame(state.events, frame))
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
  case driver_wire.link_persist(link_handle(state), seq, frame, cell) {
    Ok(Nil) -> {
      let state = deliver(state, seq, frame)
      Ok(State(..state, out: seq, kdropped: state.kack))
    }
    Error(reason) -> Error(#(reason, state))
  }
}

/// Writes a numbered frame to a greeted kernel. Until the kernel greets,
/// the frame waits for the hello, which sends every frame the kernel has
/// not seen: written now, under a seq a lagging record gave it, the kernel
/// could drop it, or take it and then take it again renumbered.
fn deliver(state: State, seq: Int, frame: String) -> State {
  let #(write_now, unsent) =
    driver_wire.deliver_decision(state.greeted, state.unsent, seq)
  use <- bool.guard(when: !write_now, return: State(..state, unsent:))
  let ack = acknowledgeable(state)
  write_envelope(state, seq, ack, frame)
  State(..state, acked: ack)
}

fn send_best_effort(message: wire.Outgoing, state: State) -> State {
  case send(message, state) {
    Ok(sent) -> sent
    Error(#(_, kept)) -> kept
  }
}

fn write_envelope(state: State, seq: Int, ack: Int, frame: String) -> Nil {
  write(state, wire.envelope(seq, ack, frame))
}

fn write(state: State, data: StringTree) -> Nil {
  driver_wire.write_transport(option.map(state.conn, to_transport), data)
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

fn probe_state(state: State) -> driver_probes.ProbeState {
  driver_probes.ProbeState(
    armed: state.probe_armed,
    seq: state.probe_seq,
    outstanding: state.probe_outstanding,
    misses: state.probe_misses,
    cpu: state.probe_cpu,
    unresponsive: state.unresponsive,
  )
}

fn apply_probe(state: State, probe: driver_probes.ProbeState) -> State {
  State(
    ..state,
    probe_armed: probe.armed,
    probe_seq: probe.seq,
    probe_outstanding: probe.outstanding,
    probe_misses: probe.misses,
    probe_cpu: probe.cpu,
    unresponsive: probe.unresponsive,
  )
}

/// What the driver remembers of a cell it sent: its deadline, when it went,
/// its first line for the displays the kernel would have written, and
/// whether the kernel journals it.
fn starting(id: String, data: String, timeout: Int, state: State) -> State {
  case driver_codec.decode_started(data) {
    Ok(#(summary, title, durable)) ->
      State(
        ..state,
        started: dict.insert(
          state.started,
          id,
          Started(
            timeout:,
            at: state.clock.now(),
            summary:,
            durable:,
            started_at: state.clock.wall(),
            title:,
          ),
        ),
      )
    // A snapshot or restore: no cell to background or journal.
    Error(Nil) -> state
  }
}

/// A cell answered as backgrounded runs on, with its deadline kept here.
/// Any other result ends the driver's interest in it.
fn ended(id: String, status: Option(CellStatus), state: State) -> State {
  use <- bool.guard(
    when: status != Some(cell_status.Backgrounded),
    return: State(
      ..state,
      started: dict.delete(state.started, id),
      running: dict.delete(state.running, id),
    ),
  )
  case dict.get(state.started, id) {
    Ok(entry) -> backgrounded(id, entry, False, state)
    Error(Nil) -> state
  }
}

fn backgrounded(
  id: String,
  entry: Started,
  synthesized: Bool,
  state: State,
) -> State {
  let due =
    driver_probes.backgrounded_due(
      entry.at,
      entry.timeout,
      state.clock.now(),
      synthesized,
    )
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
  let running_timer =
    dict.get(state.running, id)
    |> result.map(fn(cell) { cell.timer })
    |> option.from_result
  case
    driver_probes.classify_backstop(
      running_timer,
      token,
      option.is_some(state.conn),
    )
  {
    // Out of reach: the kernel keeps running it. Look again once attached.
    driver_probes.BackstopRetry(delay) -> {
      let _timer = state.clock.after(delay, Backstop(id, token))
      state
    }
    driver_probes.BackstopInterrupt(delay) -> {
      let _timer = state.clock.after(delay, BackstopKill(id, token))
      send_best_effort(wire.Interrupt(id:, reason: wire.Deadline), state)
    }
    driver_probes.BackstopIgnore -> state
  }
}

/// One probe timer at a time, only while attached with watched work. It is
/// armed on the way into every receive, so no path has to remember it. An
/// idle attached kernel costs nothing.
fn arm_probe(state: State) -> State {
  let is_watched =
    driver_probes.watched(
      option.is_some(state.active),
      state.cells,
      !dict.is_empty(state.running),
      state.busy,
    )
  use <- bool.guard(
    when: !driver_probes.should_arm_probe(
      state.probe_armed,
      option.is_some(state.conn),
      is_watched,
    ),
    return: state,
  )
  let _timer = state.clock.after(driver_probes.probe_delay_ms(), ProbeTick)
  State(..state, probe_armed: True)
}

/// The kernel answered: it can run Python, whatever its cell is doing.
fn probe_answered(seq: Int, state: State) -> State {
  let #(matched, previous, updated) =
    driver_probes.probe_answered(seq, probe_state(state))
  use <- bool.guard(when: !matched, return: state)
  case previous {
    Some(verdict) ->
      native.log(KernelAnsweringAgain(
        state.kernel,
        verdict,
        probe_detail(state),
      ))
    None -> Nil
  }
  apply_probe(state, updated)
}

fn synthesize_background(verdict: wedge.Verdict, state: State) -> State {
  let found =
    option.then(state.active, fn(active) {
      dict.get(state.started, active.id)
      |> option.from_result
      |> option.then(fn(entry) {
        driver_probes.synthesize_background_done(
          verdict,
          active.id,
          entry.at,
          entry.timeout,
          state.clock.now(),
          probe_state(state),
        )
        |> option.map(fn(done) { #(active, entry, done) })
      })
    })
  case found {
    Some(#(active, entry, done)) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Ok(done))
      backgrounded(active.id, entry, True, State(..state, active: None))
    }
    None -> state
  }
}

/// Ends a kernel past what bounded it: say so to whoever waits, journal the
/// cells backgrounded here and wake the session for them, and end it with
/// its jobs. The driver exits. The session's next open boots a fresh
/// kernel, which restores the namespace last saved to disk.
fn wedged(why: driver_probes.Why, state: State) -> Nil {
  native.log(KernelWedged(state.kernel, why, probe_detail(state)))
  note_stop(state, None, restart_log.Unresponsive)
  let note = wedged_note(why, state)
  let state = answer_wedged(note, state)
  journal_wedged(note, state)
  // A shutdown frame cannot be read by it: straight to the signal ladder.
  conn_close(state.conn)
  driver_shutdown.report(
    Wedged,
    shutdown(State(..state, conn: None), escalate_term_ms, escalate_kill_ms),
  )
}

/// A cell's threads kept the kernel past its memory cap after the cap
/// interrupted it (`albedo_cells.stop_threads`), and its done frame asks for
/// a new kernel. The kernel and its jobs end first and the caller hears the
/// result after, so the session's next cell finds this driver gone and
/// boots a fresh kernel.
fn restart(frame: kernel_frame.Frame, state: State) -> Next {
  let done = driver_codec.maps_without([dynamic.string("restart")], frame.body)
  case frame.id, state.active {
    Some(id), Some(active) if active.id == id -> {
      native.log(KernelRestart(state.kernel, MemoryCap))
      note_stop(state, None, restart_log.CapExceeded)
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      driver_shutdown.report(
        Restart,
        shutdown(
          State(..state, active: None),
          supervision.term_ms,
          supervision.kill_ms,
        ),
      )
      process.send(active.reply, Ok(driver_codec.encode_dynamic(done)))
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
      let ran =
        dict.get(state.started, active.id)
        |> result.map(fn(entry) {
          driver_codec.seconds(state.clock.now() - entry.at)
        })
        |> result.unwrap(0.0)
      process.send(
        active.reply,
        Ok(driver_codec.done_json(active.id, cell_status.Interrupted, ran, note)),
      )
      State(..state, active: None)
    }
    None -> state
  }
}

fn journal_wedged(note: String, state: State) -> Nil {
  let now = state.clock.now()
  let cells =
    dict.to_list(state.running)
    |> list.map(fn(entry) {
      let #(id, cell) = entry
      driver_codec.EndedCell(
        id,
        cell_status.Interrupted,
        driver_codec.seconds(now - cell.at),
        cell.summary,
        note,
      )
    })
  driver_probes.journal_wedged(state.host, note, cells, process.sleep)
}

fn probe_detail(state: State) -> driver_probes.ProbeDetail {
  driver_probes.probe_detail(
    probe_state(state),
    state.clock.now(),
    sample(state),
    state.cells,
    dict.keys(state.running),
  )
}

fn wedged_note(why: driver_probes.Why, state: State) -> String {
  let #(running_timeout, started_timeout) = case why {
    driver_probes.Deadline(id) -> #(
      dict.get(state.running, id)
        |> result.map(fn(cell) { cell.timeout })
        |> option.from_result,
      dict.get(state.started, id)
        |> result.map(fn(entry) { entry.timeout })
        |> option.from_result,
    )
    driver_probes.Idle(_) -> #(None, None)
  }
  driver_probes.wedged_note(
    why,
    probe_state(state),
    state.clock.now(),
    running_timeout,
    started_timeout,
  )
}

fn sample(state: State) -> process_probe.Sample {
  driver_probes.sample_local(state.remote, state.target, state.clock.sample)
}

// ---- shutdown ----

fn link_handle(state: State) -> driver_wire.LinkHandle {
  driver_wire.LinkHandle(
    owner: state.owner,
    link: state.link,
    kack: state.kack,
    kdropped: state.kdropped,
  )
}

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
    Some(_) ->
      driver_shutdown.request_shutdown(
        state,
        fn(frame, s) { send_encoded(frame, s, None) },
        fn(s) { s.greeted },
        fn(s) { s.out },
        fn(s, out) { State(..s, out:) },
        fn(s, seq, frame) { write_envelope(s, seq, acknowledgeable(s), frame) },
      )
  }
  let jobs = asked.groups
  let #(settled, shutdown_jobs) = case asked.exited || asked.conn == None {
    True -> #(asked, jobs)
    False ->
      driver_shutdown.await_exit(
        asked,
        driver_shutdown.shutdown_deadline(),
        jobs,
        fn(s) { s.groups },
        fn(selector, s) { select_conn(selector, s.conn, fn(event) { event }) },
        fn(s) { State(..s, conn: None) },
        await_exit_data,
      )
  }
  // The leader exiting does not prove its group empty: plain subprocesses
  // from a cell inherit the kernel group and can outlive it.
  let supervised =
    driver_shutdown.supervise_targets(
      settled.remote,
      settled.target,
      settled.groups,
      term,
      kill,
    )
  let outcome =
    reap_finish(
      record_lost(settled, supervised),
      supervision.verdict(supervised),
    )
  #(outcome, State(..settled, conn: None, exited: True), shutdown_jobs)
}

fn await_exit_data(data: BitArray, state: State) -> State {
  case read_wire(data, state) {
    WFrame(frame, next) -> track(frame, next)
    WHello(_, next) | WPong(_, next) | WRefused(_, next) | WSkip(next) -> next
    WInvalid -> state
  }
}

fn abandon(state: State) -> Nil {
  // Nothing said why the kernel goes: its owner ended, its connection
  // carried garbage, or its attach was refused. `record_lost` writes the line
  // for a kernel already found gone, so only the rest is logged here.
  let _noted = case state.lost {
    True -> Nil
    False -> note_stop(state, None, restart_log.Unknown)
  }
  driver_shutdown.report(
    OwnerLost,
    shutdown(state, supervision.term_ms, supervision.kill_ms),
  )
}

fn reap_start(state: State) -> Nil {
  let bridge_port = case state.conn {
    Some(Bridge(port)) -> Some(port)
    _ -> None
  }
  let #(supervised, outcome) =
    driver_shutdown.reap_start(
      state.remote,
      bridge_port,
      state.target,
      state.groups,
    )
  driver_shutdown.report(
    StartupReaped,
    reap_finish(record_lost(state, supervised), outcome),
  )
}

fn note_stop(
  state: State,
  new: Option(String),
  cause: restart_log.Cause,
) -> Nil {
  driver_shutdown.note_stop(
    state.session,
    state.kernel,
    state.opened_at,
    state.clock.now(),
    new,
    cause,
  )
}

/// A kernel found gone keeps, in the link, the jobs that ended with it. A
/// group the stop had to signal was still running when the kernel died.
/// Test supports drive this directly.
pub fn record_lost(state: State, supervised: Supervised) -> State {
  use <- bool.guard(when: !state.lost, return: state)
  let state = case
    driver_shutdown.lost_signaled_groups(state.groups, supervised)
  {
    Some(signaled) -> owns(state, signaled)
    None -> state
  }
  let note = driver_codec.death_note(state.remote, state.run_dir)
  driver_wire.link_lose(link_handle(state), note)
  note_stop(state, None, restart_log.cause_of_death(state.exit_status, note))
  state
}

fn reap_finish(
  state: State,
  outcome: Result(Nil, String),
) -> Result(Nil, String) {
  driver_shutdown.reap_finish(
    state.remote,
    state.run_dir,
    fn() { conn_close(state.conn) },
    fn() { driver_wire.link_forget(link_handle(state)) },
    outcome,
  )
}

// ---- connections and tables ----

fn to_transport(conn: Conn) -> driver_wire.Transport {
  case conn {
    Bridge(port) -> driver_wire.BridgePort(port)
    Relay(pid) -> driver_wire.RelayPid(pid)
  }
}

fn from_transport(transport: driver_wire.Transport) -> Conn {
  case transport {
    driver_wire.BridgePort(port) -> Bridge(port)
    driver_wire.RelayPid(pid) -> Relay(pid)
  }
}

fn conn_close(conn: Option(Conn)) -> Nil {
  driver_wire.close_transport(option.map(conn, to_transport))
}

/// The table `albedo_kernel_watch`, from kernel to the closure that tells
/// its watching session the kernel's facts changed.
fn watchers() -> Registry(Pid, fn() -> Nil) {
  registry.new(atom.create("albedo_kernel_watch"))
}

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(Atom)) -> Table

@external(erlang, "ets", "insert")
fn ets_insert(table: Table, entry: #(Key, Published)) -> Bool

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Table, key: Key) -> List(#(Key, Published))
