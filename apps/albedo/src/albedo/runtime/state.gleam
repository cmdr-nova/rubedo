//// The runtime actor's state, its messages, and the records they carry: the
//// `Runtime` handle, a session's `Session`, a prepared `Cached` composition.
//// The helpers here read or step that state without talking to a kernel.

import albedo/composition/composition
import albedo/composition/selection
import albedo/kernel as python
import albedo/runtime/admission
import albedo/runtime/catalog as session_catalog
import albedo/runtime/shared.{type Shared}
import albedo_model
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/compaction_prompt
import albedo_sdk/context_block.{type ContextBlock}
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/peers
import albedo_sdk/store
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A handle every process can hold and copy: the installed extensions, with
/// every plugin closure, sit behind one shared value.
pub type Runtime {
  Runtime(
    subject: Subject(Message),
    ledger: store.Store,
    installed: Shared(Installed),
    admission: admission.Pool,
  )
}

/// Fixed for the runtime's lifetime once `start_with_config` has installed.
pub type Installed {
  Installed(
    /// The harness base (`kernel/base`) every composition puts first, built
    /// once here so sessions share it with the installed extensions instead
    /// of each holding a copy.
    base: extension.Extension,
    extensions: List(extension.Extension),
    default_enabled: List(String),
    /// Installed extensions the daemon will not run, with their reasons.
    quarantined: List(extension.Quarantined),
    /// The history and workspace followers of every declared extension,
    /// quarantined ones included. Each skips when its tables do not exist, so
    /// a quarantined extension's rows still follow forks, rewinds, and
    /// worktree removal.
    followers: List(follow.Follower),
    /// The due-schedule readers of every declared extension, quarantined ones
    /// included, so saved schedules keep firing as they did when the registry
    /// read the ledger itself.
    schedules: List(fn(store.Store, Int) -> Result(List(extension.Due), String)),
    /// The session cleaners of every declared extension, quarantined ones
    /// included, so a quarantined extension's rows still clean up on deletion.
    cleaners: List(extension.Cleaner),
    /// The key environment lookups of every declared extension, quarantined
    /// ones included, which every key account reader is given.
    keys: KeyEnvironment,
    /// The Python modules every spare imports before adoption
    /// (`selection.preload_modules`).
    preload: List(String),
    /// Typed peer service registry created for this runtime.
    peers: peers.Peers,
  )
}

/// A session's composition without a kernel: everything a turn needs to build a
/// request, run hooks, and declare tools. `runtime.prepared` takes it from a
/// `Session`; `runtime.prepare_session_async` makes one without booting Python.
pub type Prepared {
  Prepared(
    id: String,
    cwd: String,
    owner: store.Store,
    composition: composition.Composition,
    instructions: List(String),
    context: List(ContextBlock),
    compaction_policy: Option(compaction_prompt.Policy),
  )
}

pub type Session {
  Session(
    id: String,
    cwd: String,
    kernel: python.Kernel,
    owner: store.Store,
    composition: composition.Composition,
    instructions: List(String),
    context: List(ContextBlock),
    /// How the kernel came to be the session's: the adopting session tells
    /// the model what happened to its namespace from this.
    origin: Origin,
    compaction_policy: Option(compaction_prompt.Policy),
  )
}

/// Facts captured before the upgrade and after runtime ownership has settled.
pub type KernelUpgrade {
  KernelUpgrade(
    state: String,
    old: Option(python.Observation),
    new: Option(python.Observation),
    session: Option(Session),
    stopped_jobs: List(String),
    warnings: List(String),
    failure: Option(String),
  )
}

/// The result after runtime ownership has settled, including a failed apply's
/// surviving kernel. Saved preferences are independent of this outcome.
pub type Application {
  Applied(
    session: Option(Session),
    tools: List(albedo_model.Tool),
    loaded_revision: Option(String),
    warnings: List(String),
  )
  ApplyFailed(session: Option(Session), reason: String)
}

/// An adopted reload candidate. The runtime retains this record in queued or
/// monitored work; the application worker borrows its handles and closes none.
pub type ReloadApplication {
  ReloadApplication(
    candidate: Cached,
    previous: Option(Session),
    reply: Subject(Application),
  )
}

/// Facts returned by a reload worker, not authority to publish its handles.
/// Reported errors retain the existing survivor check. A worker that exits
/// without reporting requires reconciliation because its effects are unknown.
pub type ReloadOutcome {
  RoutesRebound(session: Session)
  KernelReplaced(session: Session)
  KernelAbsent
  ReloadRejected(error: python.Error)
  ReloadUncertain(reason: String)
}

pub type Origin {
  /// Booted for this open; its namespace starts empty. `lost_jobs` are the
  /// `#(id, command)` the kernel it replaced was running, which ended with it
  /// or, when `unreachable`, were left in the kernel no attach could reach.
  /// `fallback` is why it runs the last python tree that booted instead of
  /// the daemon's own, which failed at startup.
  Fresh(
    lost_jobs: List(#(String, String)),
    loss_reason: Option(String),
    unreachable: Bool,
    fallback: Option(String),
  )
  /// Attached to the kernel the session already had: the namespace the
  /// session left.
  Resumed
  /// Swapped in for a stale kernel, carrying what its namespace could.
  Upgraded(python.Carried)
  /// The kernel the session had, handed back unchanged.
  Kept
}

/// One session's composition for its workspace. It survives kernel releases,
/// so catalog reads and command runs never boot Python and one session's
/// snapshot stays stable across releases; only reloads and teardown replace it.
pub type Cached {
  Cached(
    cwd: String,
    composition: composition.Composition,
    /// Shared text fragments. Only a consumer that needs a prompt joins them.
    instructions: List(String),
    context: List(ContextBlock),
    loaded_revision: Option(String),
    basis: Option(Desired),
    /// Every declared extension's followers, enabled for this session or not
    /// and quarantined or not, for host routes that change what they follow.
    followers: List(follow.Follower),
    /// Typed peer service registry passed to host routes.
    peers: peers.Peers,
    compaction_policy: Option(compaction_prompt.Policy),
  )
}

/// A retained discovery is valid only while its exact source inputs match.
/// Session reads reuse it while only `saved` matches; see `retained_desired`.
pub type Desired {
  Desired(inputs: String, saved: String, snapshot: session_catalog.Snapshot)
}

pub type CompositionObservation {
  CompositionObservation(
    discovery: session_catalog.Snapshot,
    desired_revision: String,
    loaded_revision: Option(String),
    needs_reload: Bool,
    dependencies: Dict(String, List(String)),
    quarantine: List(extension.Quarantined),
    availability: Dict(String, Bool),
    glances: List(selection.Glance),
  )
}

/// Where a session's python kernel stands, as the runtime and its clients see
/// it: not loaded, booting, held by a live link or without one, busy past a
/// restart, or gone.
pub type KernelState {
  NoKernel
  KernelBooting
  KernelAttached
  KernelReattaching
  KernelBusy
  KernelLost
}

/// The spelling of `state` on the wire.
pub fn kernel_state_name(state: KernelState) -> String {
  case state {
    NoKernel -> "none"
    KernelBooting -> "booting"
    KernelAttached -> "attached"
    KernelReattaching -> "reattaching"
    KernelBusy -> "busy"
    KernelLost -> "lost"
  }
}

pub type LoadedObservation {
  LoadedObservation(
    loaded_revision: Option(String),
    kernel: Option(python.Observation),
    phase: KernelState,
    recorded_kernel_id: Option(String),
  )
}

pub type CatalogObservation {
  CatalogObservation(
    discovery: Result(session_catalog.Snapshot, session_catalog.Failure),
    loaded_revision: Option(String),
    commands: List(#(String, command.Command(command.Context))),
    client_commands: List(
      #(String, client_api.Command, command.Command(command.Context)),
    ),
  )
}

pub type ObservationReply {
  CompositionReply(
    Subject(Result(CompositionObservation, session_catalog.Failure)),
  )
  CatalogReply(Subject(Result(CatalogObservation, session_catalog.Failure)))
}

pub type ObservationResult {
  CompositionResult(Result(CompositionObservation, session_catalog.Failure))
  CatalogResult(Result(CatalogObservation, session_catalog.Failure))
}

pub type BootRequest {
  WarmSpare(ticket: Reference)
  StopSpare(ticket: Reference, spare: python.Spare)
  StopKernel(
    id: String,
    generation: Reference,
    run: fn() -> Result(Nil, String),
  )
  Observe(
    id: String,
    home: String,
    reply: ObservationReply,
    retries: Int,
    ticket: Option(admission.Ticket),
  )
  Compose(id: String, cwd: String, generation: Reference)
  BootKernel(id: String, generation: Reference, cached: Cached)
  AttachKernel(
    id: String,
    generation: Reference,
    cached: Cached,
    reply: Subject(Nil),
  )
  UpgradeKernel(
    id: String,
    generation: Reference,
    cached: Cached,
    previous: Option(Session),
    answer: fn(Result(KernelUpgrade, String)) -> Nil,
  )
  /// Compose the saved desired selection beside the loaded one, touching no
  /// kernel; `active_strategy` is the compaction the running composition
  /// has, which the new one must not silently drop.
  RecomposeDesired(
    id: String,
    generation: Reference,
    cwd: String,
    previous: Option(Session),
    active_strategy: Option(String),
    reply: Subject(Application),
  )
  /// Swap the stale kernel an open found; the opener waits in `booting`.
  SwapStale(id: String, generation: Reference, cached: Cached, session: Session)
  /// Keep, rebind, or swap the live kernel over an adopted reload
  /// candidate. The worker borrows both compositions; only the runtime
  /// publishes or closes them.
  ApplyReload(id: String, generation: Reference, application: ReloadApplication)
}

/// An admitted worker the runtime monitors. `abandoned` is what the runtime
/// handles in place of a result if the worker exits without reporting.
pub type WorkClass {
  PreparationWork
  ObservationWork
  StopWork
}

pub type Work {
  Work(
    pid: process.Pid,
    monitor: process.Monitor,
    abandoned: Message,
    class: WorkClass,
    request: Option(BootRequest),
  )
}

pub type StopAction {
  RetireKernel
  ResetOwned(admission.Ticket)
  ForgetOwned(admission.Ticket)
  ResetKernel(Subject(Nil))
  /// A person's restart: stops what the session holds, or else what is
  /// recorded for it, keeps the composition, and answers with the outcome.
  RestartKernel(fn(Result(Nil, String)) -> Nil)
  ForgetKernel(Subject(Nil))
  DeleteKernel(Subject(Result(Nil, String)))
}

pub type Stopping {
  Stopping(
    generation: Reference,
    action: StopAction,
    reconciles: List(Reference),
    cleanup: Option(fn() -> Result(Nil, String)),
    credit: Option(Reference),
  )
}

pub type Waiter(a) {
  Waiter(ticket: Option(admission.Ticket), answer: fn(a) -> Nil)
}

pub type FailedStop {
  FailedStop(
    reason: String,
    cleanup: Option(fn() -> Result(Nil, String)),
    credit: Option(Reference),
  )
}

pub type Booting {
  Booting(
    generation: Reference,
    waiters: List(Waiter(Result(Session, python.Error))),
  )
}

pub type PreparedWork {
  CommandsOrOpen
  AttachRecorded(reply: Subject(Nil))
  UpgradeRecorded(answer: fn(Result(KernelUpgrade, String)) -> Nil)
}

pub type Preparation {
  Preparation(generation: Reference, work: PreparedWork)
}

/// Someone who needs a session's composition without its kernel.
pub type CommandWaiter {
  CommandWaiter(
    answer: fn(Result(Cached, String)) -> Nil,
    ticket: Option(admission.Ticket),
  )
}

pub type State {
  State(
    ledger: store.Store,
    sessions: Dict(String, Session),
    compositions: Dict(String, Cached),
    desired: Dict(String, Desired),
    installed: Shared(Installed),
    self: Subject(Message),
    admission: admission.Pool,
    current: Option(admission.Ticket),
    requests: Dict(admission.Ticket, Message),
    cancelled: List(#(admission.Ticket, Reference)),
    withdrawn: List(admission.Ticket),
    discarded: List(Reference),
    /// Kernels booting now, each with everyone waiting for it.
    booting: Dict(String, Booting),
    /// Kernels waiting for a boot slot, oldest first.
    waiting: List(BootRequest),
    /// Observation workers share the same admission budget as preparation.
    observing: Int,
    spares: List(python.Spare),
    /// How many spares to keep while released sessions wake.
    spare_target: Int,
    /// Until when (monotonic ms) wakes want spares warm; past
    /// it the pool drains to none.
    spare_demand: Int,
    /// False admits a warmup result; True retires it or tracks cleanup.
    warming: Dict(Reference, Bool),
    retired_spares: List(python.Spare),
    /// Unknown warmup allocations retain their budget until runtime exit.
    unconfirmed_spares: Int,
    spare_retry: Bool,
    spare_timer: Option(process.Timer),
    /// Reserved until stop confirmation; separate from boot admission.
    stopping: Dict(String, Dict(Reference, Stopping)),
    failed_stops: Dict(String, Dict(Reference, FailedStop)),
    shutdown: Option(ShutdownRequest),
    closing: Bool,
    shutdown_waiters: List(Subject(StopAnswer)),
    preparing: Dict(String, Preparation),
    /// Command reads join preparation without asking for a Python kernel.
    commands: Dict(String, List(CommandWaiter)),
    /// Set while the daemon shuts down: kernels are let go, not ended, so a
    /// restarted daemon attaches to them again.
    detaching: Bool,
    /// Extension reloads that arrived while their session's kernel was
    /// booting, attaching, or being swapped, newest first: each runs once the
    /// kernel settles, so it never races a kernel on its way in.
    deferred: Dict(String, List(Message)),
    /// Admitted workers by ticket, until their result or exit settles them.
    working: Dict(Reference, Work),
    /// Boots a session's kernel over its composition, on a boot worker:
    /// `kernels.open_with_spare` in the daemon.
    open_kernel: KernelOpener,
    /// Monotonic milliseconds, for `spare_demand`.
    now: fn() -> Int,
    /// Warms one spare kernel for the runtime, preloading these modules, on
    /// a spare worker: `python.start_spare` in the daemon.
    start_spare: fn(process.Pid, List(String)) ->
      Result(python.Spare, python.Error),
  )
}

/// How a boot worker opens a session's kernel: the store, the session id,
/// its composition, and a spare to adopt when one is ready.
pub type KernelOpener =
  fn(store.Store, String, Cached, Option(python.Spare)) ->
    Result(Session, python.Error)

/// Preparation and observation share four workers. Each class leaves one
/// slot available to the other so slow preparation cannot block reads.
pub const boot_slots = 4

pub type Message {
  Submitted(admission.Ticket, Message)
  CancelSubmitted(admission.Ticket)
  AdmissionSnapshot(Subject(String))
  AdmissionStopped
  /// The session's prepared composition, booting no kernel.
  Prepare(String, String, fn(Result(Prepared, python.Error)) -> Nil)
  FillSpares
  SpareReady(Reference, Result(python.Spare, python.Error))
  SpareAbandoned(ticket: Reference)
  SpareStopped(Reference, python.Spare, Result(Nil, String))
  SpareAvailable(Subject(Bool))
  /// Whether kernels should be released now, answered through the callback.
  WhenPressed(fn(Bool) -> Nil)
  /// A released session's wake: keep spares warm for a while.
  WantSpares
  /// The spare demand may have lapsed.
  SparesQuiet
  /// Answered through the callback, never by blocking the caller: a session
  /// actor asks and keeps serving while its kernel boots.
  Open(String, String, fn(Result(Session, python.Error)) -> Nil)
  Composed(String, Reference, Result(Cached, String))
  Booted(String, Reference, Result(Session, python.Error))
  Upgrade(String, fn(Result(KernelUpgrade, String)) -> Nil)
  UpgradedKernel(
    String,
    Reference,
    Option(Session),
    Result(KernelUpgrade, String),
    fn(Result(KernelUpgrade, String)) -> Nil,
  )
  Peek(
    String,
    String,
    Subject(
      Result(#(List(command.Command(command.Context)), command.Context), String),
    ),
  )
  Reload(String, String, selection.Change, Subject(Application))
  ReloadDesired(String, String, Subject(Application))
  /// A reload's candidate composition, not yet adopted.
  Recomposed(
    String,
    Reference,
    Option(Session),
    Result(Cached, String),
    Subject(Application),
  )
  /// A reported application outcome; worker death uses the same settlement.
  ReloadFinished(String, Reference, ReloadApplication, ReloadOutcome)
  Summaries(String, Subject(Result(List(extension.Summary), String)))
  /// The `LinkedSummaryPlugin`s of each named session's loaded composition.
  LinkedSummaries(
    List(String),
    Subject(Result(List(#(String, List(fn(List(String)) -> String))), String)),
  )
  ObserveComposition(
    String,
    String,
    Subject(Result(CompositionObservation, session_catalog.Failure)),
  )
  Observed(
    String,
    String,
    Int,
    Option(Cached),
    Result(Desired, session_catalog.Failure),
    ObservationReply,
    ObservationResult,
  )
  ObserveLoaded(String, Subject(Result(LoadedObservation, String)))
  ObserveCatalog(
    String,
    String,
    Subject(Result(CatalogObservation, session_catalog.Failure)),
  )
  PeekPrompt(String, Subject(Option(#(String, List(ContextBlock)))))
  LoadedIDs(Subject(List(String)))
  HeldKernels(Subject(List(#(String, Session))))
  RequiredReset(String)
  RequiredForget(String)
  Reset(String, Subject(Nil))
  Restart(String, fn(Result(Nil, String)) -> Nil)
  Forget(String, Subject(Nil))
  Delete(String, Subject(Result(Nil, String)))
  Stopped(String, Reference, Result(Nil, String))
  ShutdownComplete(Subject(StopAnswer), Result(Nil, String))
  /// Stop the runtime, closing its storage before the monotonic deadline.
  Stop(Subject(StopAnswer), Int)
  Detach(Subject(Nil))
  /// Attach to a session's recorded kernel without booting one.
  Reattach(String, String, Subject(Nil))
  Reattached(
    String,
    Reference,
    Cached,
    Result(Option(Session), python.Error),
    Subject(Nil),
  )
  /// A worker's result under its admission ticket. The worker waits for
  /// `settled`, sent once the runtime has accepted or released what the
  /// result carries, before it may exit.
  Finished(ticket: Reference, result: Message, settled: Subject(Nil))
  /// A monitored process ended; admitted workers are found by monitor.
  WorkerExited(process.Down)
  /// Kernel work whose worker exited without reporting: what it did to the
  /// session's kernel is unknown.
  PreparationAbandoned(BootRequest)
  BootAbandoned(String, Reference, Option(python.Spare), String)
  Abandoned(request: BootRequest, reason: String)
}

/// A kernel's origin is news once: the first session to take it tells the
/// model how it arrived (an attach after a daemon restart, a swap), and every
/// later open of the same kernel gets it as `Kept`. A kernel reattached in the
/// background at daemon start keeps its origin until its session asks.
pub fn handed_out(session: Session) -> Session {
  Session(..session, origin: Kept)
}

pub fn holding(state: State, id: String, session: Session) -> State {
  State(..state, sessions: dict.insert(state.sessions, id, session))
}

pub fn without_session(state: State, id: String) -> State {
  State(..state, sessions: dict.delete(state.sessions, id))
}

/// Whether the next open swaps this kernel: it is stale and nothing keeps it.
/// Live jobs keep an older bundle or module set; a
/// kernel on another protocol goes regardless, since it cannot be supervised.
pub fn upgradable(session: Session) -> Bool {
  swaps(python.stale(session.kernel), fn() { python.job_count(session.kernel) })
}

/// Whether a kernel stale for `stale` is swapped at the next open:
/// `live_jobs` is asked only when it decides.
pub fn swaps(stale: Option(python.Stale), live_jobs: fn() -> Int) -> Bool {
  case stale {
    None -> False
    Some(python.Protocol) -> True
    Some(_) -> live_jobs() == 0
  }
}

/// Count monitored workers, including stale generations still settling.
/// Session maps track publication and cleanup ownership, not worker capacity.
pub fn active(state: State) -> Int {
  dict.values(state.working)
  |> list.count(fn(work) { work.class != StopWork })
}

pub fn active_stops(state: State) -> Int {
  dict.values(state.working)
  |> list.count(fn(work) { work.class == StopWork })
}

/// Opens a generation for the session: its kernel work is on the way, and
/// `waiters`, plus whoever asks for the kernel meanwhile, hear how it ends.
pub fn admit(
  state: State,
  id: String,
  generation: Reference,
  waiters: List(Waiter(Result(Session, python.Error))),
) -> State {
  admission.own(state.admission, id)
  bind_current(state, id, generation)
  State(
    ..state,
    booting: dict.insert(state.booting, id, Booting(generation, waiters)),
  )
}

/// The waiters of the session's open generation, if `generation` is still it.
pub fn current_waiters(
  state: State,
  id: String,
  generation: Reference,
) -> Result(List(Waiter(Result(Session, python.Error))), Nil) {
  case dict.get(state.booting, id) {
    Ok(Booting(current, waiters)) if current == generation -> Ok(waiters)
    _ -> Error(Nil)
  }
}

/// The generation ended: what waited for the session's kernel runs now.
pub fn generation_over(state: State, id: String) -> State {
  case dict.get(state.booting, id) {
    Ok(booting) ->
      admission.release_generation(state.admission, booting.generation)
    Error(_) -> Nil
  }
  State(..state, booting: dict.delete(state.booting, id))
  |> replay(id)
}

pub fn defer(state: State, id: String, message: Message) -> State {
  let waiting = dict.get(state.deferred, id) |> result.unwrap([])
  State(
    ..state,
    deferred: dict.insert(state.deferred, id, [
      case message, state.current {
        Submitted(..), _ -> message
        _, Some(ticket) -> Submitted(ticket, message)
        _, None -> message
      },
      ..waiting
    ]),
  )
}

/// The session's kernel settled: what waited for it runs now, in order.
pub fn replay(state: State, id: String) -> State {
  dict.get(state.deferred, id)
  |> result.unwrap([])
  |> list.reverse
  |> list.each(process.send(state.self, _))
  State(..state, deferred: dict.delete(state.deferred, id))
}

/// The first `stop` call: who hears the outcome, and the monotonic time by
/// which the shutdown must have answered.
pub type ShutdownRequest {
  ShutdownRequest(reply: Subject(StopAnswer), deadline: StopDeadline)
}

/// The deadline a shutdown works to, shared between the runtime actor and
/// its shutdown worker. A later stop with an earlier deadline tightens it
/// while the worker runs, and the worker reads it at each wait.
pub type StopDeadline

/// A shared deadline at the monotonic time `at`.
pub fn stop_deadline(at: Int) -> StopDeadline {
  let deadline = atomics_new(1, [])
  let _written = atomics_put(deadline, 1, at)
  deadline
}

/// Moves the deadline to `at` when that is earlier. Only the runtime actor
/// writes it.
pub fn tighten(deadline: StopDeadline, at: Int) -> Nil {
  use <- bool.guard(when: at >= stop_deadline_at(deadline), return: Nil)
  let _written = atomics_put(deadline, 1, at)
  Nil
}

/// The deadline's monotonic time now.
pub fn stop_deadline_at(deadline: StopDeadline) -> Int {
  atomics_get(deadline, 1)
}

@external(erlang, "atomics", "new")
fn atomics_new(size: Int, options: List(Nil)) -> StopDeadline

@external(erlang, "atomics", "put")
fn atomics_put(deadline: StopDeadline, index: Int, value: Int) -> Dynamic

@external(erlang, "atomics", "get")
fn atomics_get(deadline: StopDeadline, index: Int) -> Int

/// What a stop call learned.
pub type StopAnswer {
  /// The runtime stopped. `Error` says why its storage did not finish
  /// closing.
  RuntimeStopped(cleanup: Result(Nil, String))
  /// The runtime refused or did not answer in time, so it may still be
  /// running.
  Unanswered(reason: String)
}

/// How long `runtime.stop` waits for the runtime to drain and close its
/// storage when its caller has no deadline of its own.
pub const stop_call_ms = 10_000

/// The end of a stop's wait kept for the shutdown's answer to arrive after
/// its storage close gives up.
pub const stop_reply_margin_ms = 500

/// How long one composition observation's call waits for the owner.
pub const observe_call_ms = 15_000

/// `observe_call_ms` plus a margin for the observer's reply to arrive.
pub const observe_timeout_ms = 16_000

/// Associate a producer reservation with the generation it joins.
pub fn bind_current(state: State, id: String, generation: Reference) -> Nil {
  case state.current {
    Some(ticket) -> admission.bind(ticket, id, generation)
    None -> Nil
  }
}

pub fn waiter(state: State, answer: fn(a) -> Nil) -> Waiter(a) {
  Waiter(state.current, answer)
}

pub fn stop_failure(state: State, id: String) -> Option(String) {
  dict.get(state.failed_stops, id)
  |> option.from_result
  |> option.map(fn(failures) {
    dict.values(failures)
    |> list.map(fn(failure) { failure.reason })
    |> string.join("; ")
  })
}

pub fn discarding(state: State, id: String) -> Bool {
  case dict.get(state.booting, id) {
    Ok(booting) -> list.contains(state.discarded, booting.generation)
    Error(_) -> False
  }
}

pub fn work_session(request: BootRequest) -> Result(String, Nil) {
  case request {
    Compose(id:, ..)
    | BootKernel(id:, ..)
    | SwapStale(id:, ..)
    | AttachKernel(id:, ..)
    | UpgradeKernel(id:, ..)
    | RecomposeDesired(id:, ..)
    | ApplyReload(id:, ..)
    | StopKernel(id:, ..) -> Ok(id)
    _ -> Error(Nil)
  }
}

pub fn work_generation(request: BootRequest) -> Option(#(String, Reference)) {
  case request {
    Compose(id:, generation:, ..)
    | BootKernel(id:, generation:, ..)
    | SwapStale(id:, generation:, ..)
    | AttachKernel(id:, generation:, ..)
    | UpgradeKernel(id:, generation:, ..)
    | RecomposeDesired(id:, generation:, ..)
    | ApplyReload(id:, generation:, ..) -> Some(#(id, generation))
    WarmSpare(..) | StopSpare(..) | StopKernel(..) | Observe(..) -> None
  }
}
