//// An embeddable extension runtime with a shared ledger and session-owned Python kernels.

import albedo/composition/composition
import albedo/composition/extensions
import albedo/composition/selection
import albedo/generated/sql/runtime_sql
import albedo/generated/sql/workspace/worktree_sql
import albedo/kernel as python
import albedo/kernel/base
import albedo/kernel/events as kernel_events
import albedo/kernel/journal
import albedo/kernel/link
import albedo/kernel/tool as cell_tool
import albedo/observation/bus
import albedo/runtime/admission
import albedo/runtime/boot
import albedo/runtime/catalog as session_catalog
import albedo/runtime/clip_cost
import albedo/runtime/kernels
import albedo/runtime/media_copies
import albedo/runtime/preparation
import albedo/runtime/reload
import albedo/runtime/requests
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo/runtime/upgrade
import albedo/session/inbox
import albedo/session/session_configuration
import albedo/settings/core_settings
import albedo/storage/core_store
import albedo/workspace/worktree
import albedo_clock
import albedo_env
import albedo_env/log
import albedo_model as types
import albedo_process
import albedo_process/memo
import albedo_protect
import albedo_sdk/command
import albedo_sdk/compaction
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/history as sdk_history
import albedo_sdk/hook
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/media_facts
import albedo_sdk/oauth
import albedo_sdk/peers
import albedo_sdk/profiles as configuration
import albedo_sdk/settings
import albedo_sdk/startup
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

/// The handle every caller holds; see `runtime/state`.
pub type Runtime =
  runtime_state.Runtime

/// A session's composition without a kernel; see `runtime/state`.
pub type Prepared =
  runtime_state.Prepared

/// A named extension context block, rendered only at request construction.
pub type ContextBlock =
  context_block.ContextBlock

/// One session's kernel and prepared composition; see `runtime/state`.
pub type Session =
  runtime_state.Session

pub type Origin =
  runtime_state.Origin

pub type KernelUpgrade =
  runtime_state.KernelUpgrade

pub type CompositionObservation =
  runtime_state.CompositionObservation

pub type LoadedObservation =
  runtime_state.LoadedObservation

pub type CatalogObservation =
  runtime_state.CatalogObservation

pub fn upgrade_async(
  runtime: Runtime,
  id: String,
  answer: fn(Result(KernelUpgrade, String)) -> Nil,
) -> Nil {
  let _submitted =
    submit(
      runtime,
      admission.Preparation,
      id,
      runtime_state.Upgrade(id, _),
      answer,
      Error,
    )
  Nil
}

fn submit(
  runtime: Runtime,
  class: admission.Class,
  id: String,
  message: fn(fn(a) -> Nil) -> runtime_state.Message,
  answer: fn(a) -> Nil,
  failed: fn(String) -> a,
) -> Result(admission.Ticket, admission.Refusal) {
  let outcome =
    admission.submit(
      runtime.admission,
      class,
      id,
      fn(ticket) {
        message(fn(value) { admission.complete(ticket, fn() { answer(value) }) })
      },
      fn(reason) { answer(failed(reason)) },
    )
  case outcome {
    Ok(_) -> outcome
    Error(refusal) -> {
      answer(failed(refusal_reason(refusal)))
      outcome
    }
  }
}

fn call(
  runtime: Runtime,
  class: admission.Class,
  id: String,
  message: fn(Subject(a)) -> runtime_state.Message,
  timeout: Int,
  failed: fn(String) -> a,
) -> a {
  admission.call(runtime.admission, class, id, message, timeout, failed)
}

pub fn observe_composition(
  runtime: Runtime,
  home: String,
  id: String,
) -> Result(CompositionObservation, session_catalog.Failure) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.ObserveComposition(home, id, _),
    runtime_state.observe_call_ms,
    fn(reason) { Error(session_catalog.Failed(reason)) },
  )
}

/// One bounded read of the runtime actor, or why it could not answer.
fn ask(
  runtime: Runtime,
  timeout: Int,
  message: fn(Subject(Result(a, String))) -> runtime_state.Message,
  _what: String,
) -> Result(a, String) {
  call(runtime, admission.Observation, "", message, timeout, Error)
}

/// Sessions with an actual prepared composition; observing this set does not
/// prepare another session or attach its kernel.
pub fn loaded_sessions(runtime: Runtime) -> List(String) {
  call(runtime, admission.Observation, "", runtime_state.LoadedIDs, 5000, fn(_) {
    []
  })
}

/// Every kernel the runtime holds, by session, whether or not a session actor
/// has claimed it.
pub fn held_kernels(runtime: Runtime) -> List(#(String, Session)) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.HeldKernels,
    5000,
    fn(reason) {
      // nolint: avoid_panic -- Public non-Result API; dead runtime is a fatal host invariant violation.
      panic as reason
    },
  )
}

/// Desired discovery and retained commands are independent observations. A
/// failed desired read cannot erase the composition the owner actually loaded.
pub fn observe_catalog(
  runtime: Runtime,
  home: String,
  id: String,
) -> Result(CatalogObservation, session_catalog.Failure) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.ObserveCatalog(home, id, _),
    runtime_state.observe_call_ms,
    fn(reason) { Error(session_catalog.Failed(reason)) },
  )
}

/// Observe retained loaded state even when desired discovery is unreadable.
pub fn observe_loaded(
  runtime: Runtime,
  id: String,
  waiting timeout: Int,
) -> Result(LoadedObservation, String) {
  ask(
    runtime,
    timeout,
    runtime_state.ObserveLoaded(id, _),
    "loaded observation",
  )
}

pub fn start(database: String) -> Result(Runtime, actor.StartError) {
  start_with_config(
    database,
    startup.measure("extension declarations", extensions.defaults),
  )
}

pub fn start_with_extensions(
  database: String,
  installed: List(extension.Extension),
) -> Result(Runtime, actor.StartError) {
  start_with_config(
    database,
    extensions.Config(
      installed,
      list.map(installed, fn(extension) { extension.name }),
    ),
  )
}

pub fn start_with_config(
  database: String,
  config: extensions.Config,
) -> Result(Runtime, actor.StartError) {
  start_with_options(database, config, default_options())
}

/// What a runtime takes from its surroundings besides its store and
/// extensions. A test replaces them to hold kernel boots and place time.
pub type Options {
  Options(
    /// Opens each session's kernel on a boot worker.
    open_kernel: runtime_state.KernelOpener,
    /// Spares to keep warm while released sessions wake.
    spares: Int,
    /// Monotonic milliseconds, for how long spares stay wanted.
    now: fn() -> Int,
    /// Warms one spare kernel, preloading the given modules.
    start_spare: fn(Pid, List(String)) -> Result(python.Spare, python.Error),
  )
}

/// The daemon's: real kernels, `ALBEDO_KERNEL_SPARES` spares (2 when
/// unset), and the monotonic clock.
pub fn default_options() -> Options {
  Options(
    open_kernel: kernels.open_with_spare,
    spares: spare_target(),
    now: albedo_clock.monotonic_ms,
    start_spare: python.start_spare,
  )
}

/// `start_with_config` with `options` in place of the daemon's own.
pub fn start_with_options(
  database: String,
  config: extensions.Config,
  options: Options,
) -> Result(Runtime, actor.StartError) {
  let Options(open_kernel:, spares:, now:, start_spare:) = options
  let installed = config.extensions
  let default_enabled = config.default_enabled
  // Extension setup includes schema creation and may wait on a busy disk.
  // Keep startup finite, but allow slow machines enough time to finish.
  actor.new_with_initialiser(60_000, fn(subject) {
    albedo_process.label(atom.create("albedo_runtime"), database)
    use ledger <- result.try(
      startup.measure("open connections", fn() {
        store.start(database, runtime_sql.configure_store, core_store.tables())
      })
      |> result.map_error(fn(error) {
        "could not open storage: " <> albedo_process.describe_start_error(error)
      }),
    )
    // A failed setup still owns the ledger: close it before the error escapes.
    use _ <- result.try(
      startup.measure("kernel storage", fn() { prepare_kernel_storage(ledger) })
      |> result.map_error(fn(error) {
        close_after_failed_start(ledger)
        error
      }),
    )
    use peer_registry <- result.try(start_runtime_peers(ledger, installed))
    use installation <- result.try(
      startup.measure("extensions", fn() {
        extension.install(
          installed,
          default_enabled,
          [base.name, ..core_settings.names()],
          extension.Startup(
            inbox.extension_inbox(),
            bus.invalidate,
            selection.capability(installed, default_enabled),
            peer_registry,
            extension.unscoped(ledger),
            kernel_events.capability(),
          ),
        )
      })
      |> result.map_error(fn(error) {
        close_after_failed_start(ledger)
        error
      }),
    )
    let #(installed, quarantined) = installation
    list.each(quarantined, fn(failure) {
      log.warning(
        "extension " <> failure.name <> " is quarantined: " <> failure.reason,
      )
    })
    let harness = base.contribution()
    let installed =
      shared.publish(runtime_state.Installed(
        harness,
        installed,
        default_enabled,
        quarantined,
        extension.followers(config.extensions),
        extension.schedules(config.extensions),
        extension.cleaners(installed),
        extension.key_environment(config.extensions),
        selection.preload_modules(harness, installed, default_enabled),
        peer_registry,
      ))
    let admission =
      admission.start(
        subject,
        runtime_state.Submitted,
        runtime_state.CancelSubmitted,
      )
    process.send(subject, runtime_state.FillSpares)
    release_on_exit(installed)
    Ok(
      actor.initialised(runtime_state.State(
        ledger: ledger,
        sessions: dict.new(),
        compositions: dict.new(),
        desired: dict.new(),
        installed: installed,
        self: subject,
        admission: admission,
        current: None,
        requests: dict.new(),
        cancelled: [],
        withdrawn: [],
        discarded: [],
        booting: dict.new(),
        waiting: [],
        observing: 0,
        spares: [],
        spare_target: spares,
        // Monotonic time may be negative: no demand is "until now".
        spare_demand: now(),
        warming: dict.new(),
        retired_spares: [],
        unconfirmed_spares: 0,
        spare_retry: False,
        spare_timer: None,
        stopping: dict.new(),
        failed_stops: dict.new(),
        shutdown: None,
        closing: False,
        shutdown_waiters: [],
        preparing: dict.new(),
        commands: dict.new(),
        detaching: False,
        deferred: dict.new(),
        working: dict.new(),
        open_kernel: open_kernel,
        now: now,
        start_spare: start_spare,
      ))
      // Admitted workers are monitored; their exits arrive beside messages.
      |> actor.selecting(
        process.new_selector()
        |> process.select(subject)
        |> process.select_specific_monitor(
          process.monitor(admission.owner(admission)),
          fn(_) { runtime_state.AdmissionStopped },
        )
        |> process.select_monitors(runtime_state.WorkerExited),
      )
      |> actor.returning(runtime_state.Runtime(
        subject,
        ledger,
        installed,
        admission,
      )),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn start_runtime_peers(
  ledger: store.Store,
  installed: List(extension.Extension),
) -> Result(peers.Peers, String) {
  use #(peer_registry, stop_peers) <- result.try(
    peers.start(list.map(installed, fn(item) { item.name }))
    |> result.map_error(fn(error) {
      close_after_failed_start(ledger)
      error
    }),
  )
  use _ <- result.try(
    storage.stop_before_close(storage.host(ledger), stop_peers)
    |> result.map_error(fn(error) {
      stop_peers()
      close_after_failed_start(ledger)
      error
    }),
  )
  Ok(peer_registry)
}

pub fn ledger(runtime: Runtime) -> store.Store {
  runtime.ledger
}

pub fn peers(runtime: Runtime) -> peers.Peers {
  shared.read(runtime.installed).peers
}

/// The kernel's tables, whichever extensions are installed or enabled: every
/// session runs a kernel. The cell journal comes first, then the links that
/// reach detached kernels; then kernels a previous daemon left in this home's
/// run directories are recorded again. A failed reconciliation is reported
/// and leaves those kernels unrecorded; it does not stop the daemon.
fn prepare_kernel_storage(ledger: store.Store) -> Result(Nil, String) {
  use _ <- result.try(
    store.initialise(ledger, fn() {
      use _ <- result.try(journal.initialise(storage.host(ledger)))
      store.query(ledger, link.apply)
    }),
  )
  case albedo_protect.guarded(fn() { link.reconcile(ledger) }) {
    Ok(Nil) -> Nil
    Error(reason) -> log.warning("kernel identity reconciliation: " <> reason)
  }
  Ok(Nil)
}

/// Apply installed extensions' data upgrades after core storage is ready, before
/// opening sessions. Embedding hosts supply their own pre-upgrade backup path.
pub fn migrate(
  runtime: Runtime,
  home: String,
  backup: String,
) -> Result(List(#(String, Int)), String) {
  extension.migrate(
    installed(runtime),
    runtime.ledger,
    home,
    worktree.origins(),
    backup,
  )
}

/// The kernel's and the worktree service's cleanup for a deleted session,
/// then each installed extension's.
pub fn cleaners(runtime: Runtime) -> List(extension.Cleaner) {
  [
    link.forget_session,
    worktree_sql.forget_session,
    ..shared.read(runtime.installed).cleaners
  ]
}

pub fn open_session(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(Session, python.Error) {
  use id <- result.try(kernels.checked_id(id))
  call(
    runtime,
    admission.Preparation,
    id,
    fn(reply) { runtime_state.Open(id, cwd, process.send(reply, _)) },
    180_000,
    fn(reason) { Error(python.Unavailable(reason)) },
  )
}

/// Ask for a session's kernel; `answer` runs once it is ready or has failed.
/// Kernels boot a few at a time outside this actor, so asking never blocks.
pub fn open_session_async(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Session, python.Error)) -> Nil,
) -> Nil {
  case kernels.checked_id(id) {
    Ok(id) -> {
      let _submitted =
        submit(
          runtime,
          admission.Preparation,
          id,
          runtime_state.Open(id, cwd, _),
          answer,
          fn(reason) { Error(python.Unavailable(reason)) },
        )
      Nil
    }
    Error(invalid) -> answer(Error(invalid))
  }
}

/// The session's composition for `cwd`, prepared without booting a kernel;
/// `answer` runs once it is ready or has failed.
pub fn prepare_session_async(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Prepared, python.Error)) -> Nil,
) -> Nil {
  case kernels.checked_id(id) {
    Ok(id) -> {
      let _submitted = prepare_session_request(runtime, id, cwd, answer)
      Nil
    }
    Error(invalid) -> answer(Error(invalid))
  }
}

/// Return the cancellation handle for the same preparation used by async callers.
pub fn prepare_session_request(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Prepared, python.Error)) -> Nil,
) -> Result(admission.Ticket, admission.Refusal) {
  case kernels.checked_id(id) {
    Error(invalid) -> {
      answer(Error(invalid))
      Error(admission.InvalidRequest)
    }
    Ok(id) ->
      submit(
        runtime,
        admission.Preparation,
        id,
        runtime_state.Prepare(id, cwd, _),
        answer,
        fn(reason) { Error(python.Unavailable(reason)) },
      )
  }
}

pub fn cancel_request_ticket(ticket: admission.Ticket) -> Nil {
  admission.cancel(ticket)
}

/// A cancellable kernel request for actors that own parked work.
pub fn open_session_request(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Session, python.Error)) -> Nil,
) -> Result(admission.Ticket, admission.Refusal) {
  case kernels.checked_id(id) {
    Error(invalid) -> {
      answer(Error(invalid))
      Error(admission.InvalidRequest)
    }
    Ok(id) ->
      submit(
        runtime,
        admission.Preparation,
        id,
        runtime_state.Open(id, cwd, _),
        answer,
        fn(reason) { Error(python.Unavailable(reason)) },
      )
  }
}

pub fn prepare_session(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(Prepared, python.Error) {
  use id <- result.try(kernels.checked_id(id))
  call(
    runtime,
    admission.Preparation,
    id,
    fn(reply) { runtime_state.Prepare(id, cwd, process.send(reply, _)) },
    60_000,
    fn(reason) { Error(python.Unavailable(reason)) },
  )
}

/// The kernel-free part of a session.
pub fn prepared(session: Session) -> Prepared {
  runtime_state.Prepared(
    session.id,
    session.cwd,
    session.owner,
    session.composition,
    session.instructions,
    session.context,
    session.compaction_policy,
  )
}

/// Save a desired extension choice and apply it to an idle session.
pub fn reload_extension(
  runtime: Runtime,
  id: String,
  cwd: String,
  name: String,
  enabled: Bool,
) -> Result(Session, String) {
  use replaced <- result.try(change_extension(
    runtime,
    id,
    cwd,
    selection.SetSession(name, enabled),
  ))
  case replaced {
    Some(session) -> Ok(session)
    None ->
      open_session(runtime, id, cwd)
      |> result.map_error(string.inspect)
  }
}

/// Save and apply a choice. Callers owning a live session use `apply_change`
/// so failures also update their kernel handle.
fn change_extension(
  runtime: Runtime,
  id: String,
  cwd: String,
  change: selection.Change,
) -> Result(Option(Session), String) {
  application_result(apply_change(runtime, id, cwd, change))
}

/// Prepare the saved composition before replacing the running one. A live
/// kernel keeps its namespace through a route rebind or native state carry;
/// a parked session remains parked. Preparation and kernel work run outside
/// the runtime owner, while opens and further reloads wait for this decision.
pub fn reload_desired(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(Option(Session), String) {
  application_result(apply_desired(runtime, id, cwd))
}

pub fn apply_change(
  runtime: Runtime,
  id: String,
  cwd: String,
  change: selection.Change,
) -> runtime_state.Application {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.Reload(id, cwd, change, _),
    180_000,
    runtime_state.ApplyFailed(None, _),
  )
}

pub fn apply_desired(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> runtime_state.Application {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.ReloadDesired(id, cwd, _),
    180_000,
    runtime_state.ApplyFailed(None, _),
  )
}

fn application_result(
  outcome: runtime_state.Application,
) -> Result(Option(Session), String) {
  case outcome {
    runtime_state.Applied(session:, ..) -> Ok(session)
    runtime_state.ApplyFailed(_, reason) -> Error(reason)
  }
}

/// The currently loaded prompt, without preparing or applying saved choices.
pub fn peek_prompt(
  runtime: Runtime,
  id: String,
) -> Option(#(String, List(ContextBlock))) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.PeekPrompt(id, _),
    10_000,
    fn(reason) {
      // nolint: avoid_panic -- Public non-Result API; dead runtime is a fatal host invariant violation.
      panic as reason
    },
  )
}

/// Extension context blocks included in this session's system instructions.
pub fn context(prepared: Prepared) -> List(ContextBlock) {
  prepared.context
}

pub fn extension_summaries(
  runtime: Runtime,
  id: String,
) -> Result(List(extension.Summary), String) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.Summaries(id, _),
    10_000,
    Error,
  )
}

/// The `LinkedSummaryPlugin`s active in each named session's loaded
/// composition, for the host to run outside the runtime actor: none for a
/// session with no composition loaded. One read for every session, so a
/// link change takes one observation slot whatever its size. Waits at most
/// `timeout` ms.
pub fn linked_summaries(
  runtime: Runtime,
  ids: List(String),
  timeout: Int,
) -> Result(List(#(String, List(fn(List(String)) -> String))), String) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.LinkedSummaries(ids, _),
    timeout,
    Error,
  )
}

/// Queue a reset before any later open sent by the same session process.
/// Its reply is consumed off-actor; an expired wait never repeats the reset.
pub fn reset_session_async(runtime: Runtime, id: String) -> Nil {
  admission.required(runtime.admission, id, admission.Reset, fn() {
    runtime_state.RequiredReset(id)
  })
}

/// Queue a restart before any later open sent by the same session process:
/// it stops the kernel the runtime holds for the session, or else the one
/// recorded for it, and keeps the composition. `answer` runs in the runtime
/// with the stop's outcome.
pub fn restart_session_async(
  runtime: Runtime,
  id: String,
  answer: fn(Result(Nil, String)) -> Nil,
) -> Nil {
  let _submitted =
    submit(
      runtime,
      admission.Lifecycle,
      id,
      runtime_state.Restart(id, _),
      answer,
      Error,
    )
  Nil
}

/// Queue a forget without waiting for kernel shutdown.
pub fn forget_session_async(runtime: Runtime, id: String) -> Nil {
  admission.required(runtime.admission, id, admission.Forget, fn() {
    runtime_state.RequiredForget(id)
  })
}

/// Drop the kernel but keep its prepared composition.
pub fn reset_session(runtime: Runtime, id: String) -> Nil {
  call(
    runtime,
    admission.Lifecycle,
    id,
    runtime_state.Reset(id, _),
    10_000,
    fn(reason) {
      reset_session_async(runtime, id)
      // nolint: avoid_panic -- Public non-Result API; dead or timed-out runtime is fatal after queuing async reset.
      panic as reason
    },
  )
}

/// Drop the session's kernel and its prepared composition together.
pub fn forget_session(runtime: Runtime, id: String) -> Nil {
  call(
    runtime,
    admission.Lifecycle,
    id,
    runtime_state.Forget(id, _),
    10_000,
    fn(reason) {
      forget_session_async(runtime, id)
      // nolint: avoid_panic -- Public non-Result API; dead or timed-out runtime is fatal after queuing async forget.
      panic as reason
    },
  )
}

/// Remove runtime state only after supervising the actual recorded processes.
pub fn delete_session(runtime: Runtime, id: String) -> Result(Nil, String) {
  call(
    runtime,
    admission.Lifecycle,
    id,
    runtime_state.Delete(id, _),
    30_000,
    Error,
  )
}

/// This session's materialized commands and their state context, served from
/// the prepared composition without opening a kernel.
pub fn peek_commands(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(#(List(command.Command(command.Context)), command.Context), String) {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.Peek(id, cwd, _),
    15_000,
    Error,
  )
}

/// Command reads reserve capacity before allocating their completion relay.
pub fn peek_commands_async(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(
    Result(#(List(command.Command(command.Context)), command.Context), String),
  ) -> Nil,
) -> Nil {
  case
    admission.submit_subject(
      runtime.admission,
      admission.Preparation,
      id,
      runtime_state.Peek(id, cwd, _),
      15_000,
      answer,
      fn(reason) { answer(Error(reason)) },
    )
  {
    Ok(_) -> Nil
    Error(refusal) -> answer(Error(refusal_reason(refusal)))
  }
}

fn refusal_reason(refusal: admission.Refusal) -> String {
  case refusal {
    admission.Overloaded -> "runtime admission is full"
    admission.PayloadTooLarge ->
      "runtime request exceeds the admission payload budget"
    admission.OwnerStopped -> "runtime owner is unavailable"
    admission.InvalidRequest -> "invalid runtime session request"
  }
}

/// Closes the ledger of a runtime that failed to start. The start's own error
/// is what its caller gets, so a close that did not finish is logged.
fn close_after_failed_start(ledger: store.Store) -> Nil {
  case store.close(ledger) {
    Ok(Nil) -> Nil
    Error(_) ->
      log.warning(
        "runtime start: storage did not finish closing after the failure",
      )
  }
}

/// Releases `installed` once the calling process, the runtime actor, exits
/// however it ends. A shutdown releases it before answering; this covers a
/// crash, which nobody answers.
fn release_on_exit(installed: shared.Shared(runtime_state.Installed)) -> Nil {
  let owner = process.self()
  let _watcher =
    process.spawn_unlinked(fn() {
      let watched = process.monitor(owner)
      process.new_selector()
      |> process.select_specific_monitor(watched, fn(_) { Nil })
      |> process.selector_receive_forever
      shared.release(installed)
    })
  Nil
}

/// `stop_by` ten seconds from now, for callers with no deadline of their own.
pub fn stop(runtime: Runtime) -> Nil {
  stop_by(runtime, albedo_clock.monotonic_ms() + runtime_state.stop_call_ms)
}

/// Drains the runtime and closes its storage, answering by the monotonic
/// `deadline`. The storage close must finish `stop_reply_margin_ms` before
/// it, so the answer arrives in time. A caller with its own deadline, such as
/// the daemon's shutdown drain, passes it down so this wait ends first.
///
/// Panics with the reason when the storage close was not confirmed, so the
/// drain reports the step as failed instead of halting as if the database
/// were whole. The runtime releases its installed extensions itself as it
/// stops, whether or not the caller is still waiting: one that did not
/// answer may still be running, and its callers still read them.
pub fn stop_by(runtime: Runtime, deadline: Int) -> Nil {
  let answer =
    call(
      runtime,
      admission.Control,
      "",
      runtime_state.Stop(_, deadline - runtime_state.stop_reply_margin_ms),
      int.max(0, deadline - albedo_clock.monotonic_ms()),
      runtime_state.Unanswered,
    )
  case answer {
    runtime_state.RuntimeStopped(Ok(Nil)) -> Nil
    runtime_state.RuntimeStopped(Error(reason)) -> panic as reason
    runtime_state.Unanswered(reason) -> panic as reason
  }
}

/// From now on, closing a session or stopping the runtime lets its kernel go
/// instead of ending it: a daemon shutting down calls this first, so the
/// kernels keep their namespaces and jobs for the next daemon.
pub fn detach_kernels(runtime: Runtime) -> Nil {
  call(runtime, admission.Control, "", runtime_state.Detach, 10_000, fn(reason) {
    // nolint: avoid_panic -- Shutdown control call must confirm detach or fail the drain step.
    panic as reason
  })
}

/// Attach every recorded kernel again, one at a time in the background, so
/// a restarted daemon hears their late results and job wakes without waiting
/// for each session to need its kernel. A kernel that is gone is forgotten.
/// `awaited` hears each session whose kernel came back running a job that
/// will wake it, one not started as a service.
pub fn resume_kernels(runtime: Runtime, awaited: fn(String) -> Nil) -> Nil {
  let ledger = runtime.ledger
  let recovered =
    admission.background(runtime.admission, fn() {
      list.each(python.recorded(ledger), fn(entry) {
        let #(id, cwd) = entry
        call(
          runtime,
          admission.Preparation,
          id,
          runtime_state.Reattach(id, cwd, _),
          60_000,
          fn(_) { Nil },
        )
        case awaiting_jobs(runtime, id) {
          True -> awaited(id)
          False -> Nil
        }
      })
    })
  case recovered {
    Ok(_) -> Nil
    Error(refusal) -> log.warning(refusal_reason(refusal))
  }
  Nil
}

/// Reattach only a recorded kernel, without starting a replacement. A caller
/// reads held_kernels afterward to distinguish a live kernel from a dead record.
pub fn reattach_session(runtime: Runtime, id: String, cwd: String) -> Nil {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.Reattach(id, cwd, _),
    60_000,
    fn(reason) {
      // nolint: avoid_panic -- Public non-Result API; dead runtime is a fatal host invariant violation.
      panic as reason
    },
  )
}

/// Whether the kernel held for session `id` runs a job that will wake it,
/// one not started as a service. False when no kernel is held or it cannot
/// say. Answers without the session's actor, so any session may ask it of
/// another.
pub fn awaiting_jobs(runtime: Runtime, id: String) -> Bool {
  case observe_loaded(runtime, id, waiting: 5000) {
    Ok(runtime_state.LoadedObservation(kernel: Some(observed), ..)) ->
      python.awaits_jobs(observed)
    _ -> False
  }
}

pub fn origin(session: Session) -> Origin {
  session.origin
}

pub fn kernel_observation(session: Session) -> Result(python.Observation, Nil) {
  python.observation(session.kernel)
}

pub fn alive(session: Session) -> Bool {
  python.alive(session.kernel)
}

pub fn interrupt(session: Session) -> Nil {
  python.interrupt(session.kernel)
}

pub fn warnings(session: Session) -> List(String) {
  composition.warnings(session.composition)
}

pub fn prepared_warnings(prepared: Prepared) -> List(String) {
  composition.warnings(prepared.composition)
}

pub fn kernel_pid(session: Session) -> Result(Int, Nil) {
  python.os_pid(session.kernel)
}

/// Background jobs whose groups the kernel still owns, local or remote. A
/// released kernel would kill them, so the idle sweep keeps kernels with
/// live jobs alive.
pub fn job_count(session: Session) -> Int {
  python.job_count(session.kernel)
}

/// Stop one background job by id.
pub fn stop_job(session: Session, id: String) -> Result(Nil, python.StopError) {
  python.stop_job(session.kernel, id)
}

pub fn save_state(
  session: Session,
  path: String,
  timeout_ms: Int,
) -> Result(python.Saved, python.Error) {
  python.snapshot(session.kernel, path, timeout_ms)
}

pub fn load_state(
  session: Session,
  path: String,
  timeout_ms: Int,
) -> Result(python.Saved, python.Error) {
  python.restore(session.kernel, path, timeout_ms)
}

pub type Execution {
  Execution(cell_id: String, result: Result(python.Outcome, python.Error))
}

pub fn execute(
  runtime: Runtime,
  session: Session,
  code: String,
  timeout_ms: Int,
) -> Result(Execution, String) {
  use _ <- result.try(owned_by(runtime, session.owner))
  use id <- result.try(journal.begin(
    storage.host(runtime.ledger),
    session.id,
    code,
  ))
  let outcome =
    python.execute_saved(
      session.kernel,
      id,
      code,
      timeout_ms,
      types.any_images,
      types.any_images.clip_budget,
      False,
      False,
    )
    |> result.map(fn(ran) { ran.0 })
  use _ <- result.try(journal.settle(
    storage.host(runtime.ledger),
    id,
    outcome,
    [],
    None,
  ))
  Ok(Execution(id, outcome))
}

pub fn cell(runtime: Runtime, id: String) -> Result(journal.Cell, String) {
  journal.get(storage.host(runtime.ledger), id)
}

fn owned_by(runtime: Runtime, owner: store.Store) -> Result(Nil, String) {
  use <- bool.guard(when: owner == runtime.ledger, return: Ok(Nil))
  Error("session belongs to another runtime")
}

fn continue(state: runtime_state.State) -> actor.Next(runtime_state.State, a) {
  admission.retain_resources(
    state.admission,
    list.append(dict.keys(state.compositions), dict.keys(state.sessions))
      |> list.append(dict.keys(state.booting))
      |> list.append(dict.keys(state.stopping))
      |> list.append(dict.keys(state.failed_stops))
      |> list.append(
        dict.values(state.working)
        |> list.filter_map(fn(work) {
          work.request
          |> option.to_result(Nil)
          |> result.try(runtime_state.work_session)
        }),
      ),
  )
  case state.shutdown {
    Some(runtime_state.ShutdownRequest(reply, deadline)) if !state.closing ->
      case
        dict.size(state.booting) == 0
        && dict.size(state.stopping) == 0
        && state.observing == 0
        && dict.size(state.warming) == 0
      {
        True ->
          actor.continue(
            runtime_state.State(
              ..boot.shutdown(state, reply, deadline),
              closing: True,
            ),
          )
        False -> actor.continue(state)
      }
    _ -> actor.continue(state)
  }
}

fn handle(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  let state =
    runtime_state.State(
      ..state,
      current: None,
      requests: dict.filter(state.requests, fn(ticket, _) {
        admission.retained(ticket)
      }),
      withdrawn: list.filter(state.withdrawn, admission.retained),
    )
  let state =
    list.fold(dict.keys(state.requests), state, fn(state, ticket) {
      case admission.live(ticket) || list.contains(state.withdrawn, ticket) {
        True -> state
        False -> requests.cancel(state, ticket)
      }
    })
  case message {
    runtime_state.Submitted(ticket, request) ->
      case
        admission.live(ticket)
        || dict.has_key(state.requests, ticket)
        && requests.preserves_intent(request)
      {
        True ->
          handle_request(
            runtime_state.State(
              ..state,
              current: Some(ticket),
              requests: dict.insert(state.requests, ticket, request),
            ),
            request,
          )
        False -> {
          admission.release(ticket)
          continue(state)
        }
      }
    runtime_state.CancelSubmitted(ticket) ->
      continue(requests.cancel(state, ticket) |> boot.boot_next)
    _ -> handle_request(state, message)
  }
}

fn handle_request(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  let unavailable = unavailable_reason(state, message)
  case unavailable {
    Some(reason) ->
      case refuse(state, message, reason) {
        True -> continue(state)
        False -> dispatch(state, message)
      }
    None ->
      case message {
        runtime_state.Open(id, cwd, answer) ->
          case
            !dict.has_key(state.stopping, id)
            && !dict.has_key(state.deferred, id)
            && option.is_some(runtime_state.stop_failure(state, id))
          {
            True ->
              continue(reconcile_open(state, id, cwd, answer) |> boot.boot_next)
            False -> dispatch(state, message)
          }
        _ -> dispatch(state, message)
      }
  }
}

fn unavailable_reason(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> Option(String) {
  use <- bool.guard(
    when: option.is_some(state.shutdown),
    return: Some("runtime is shutting down"),
  )
  case message {
    runtime_state.Open(id, ..) -> open_stop_failure(state, id)
    runtime_state.Upgrade(id, ..)
    | runtime_state.Reattach(id, ..)
    | runtime_state.Reload(id, ..)
    | runtime_state.ReloadDesired(id, ..) ->
      runtime_state.stop_failure(state, id)
      |> option.map(fn(reason) {
        "previous kernel stop is unconfirmed: " <> reason
      })
    _ -> None
  }
}

fn open_stop_failure(state: runtime_state.State, id: String) -> Option(String) {
  use <- bool.guard(
    when: dict.has_key(state.stopping, id) || dict.has_key(state.deferred, id),
    return: None,
  )
  use reason <- option.then(runtime_state.stop_failure(state, id))
  use <- bool.guard(when: !live_unstopped_kernel(state, id), return: None)
  Some("previous kernel stop is unconfirmed: " <> reason)
}

fn live_unstopped_kernel(state: runtime_state.State, id: String) -> Bool {
  case dict.get(state.sessions, id) {
    Ok(session) ->
      python.alive(session.kernel) && !python.stopped(session.kernel)
    Error(Nil) -> False
  }
}

fn reconcile_open(
  state: runtime_state.State,
  id: String,
  cwd: String,
  answer: fn(Result(runtime_state.Session, python.Error)) -> Nil,
) -> runtime_state.State {
  let self = state.self
  let ticket = state.current
  kernels.begin_stop(
    state,
    id,
    runtime_state.RestartKernel(fn(outcome) {
      case outcome {
        Ok(Nil) ->
          process.send(self, case ticket {
            Some(ticket) ->
              runtime_state.Submitted(
                ticket,
                runtime_state.Open(id, cwd, answer),
              )
            None -> runtime_state.Open(id, cwd, answer)
          })
        Error(reason) ->
          answer(
            Error(python.Unavailable(
              "previous kernel stop is unconfirmed: " <> reason,
            )),
          )
      }
    }),
  )
}

fn refuse(
  state: runtime_state.State,
  message: runtime_state.Message,
  reason: String,
) -> Bool {
  case message {
    runtime_state.Open(_, _, answer) -> {
      answer(Error(python.Unavailable(reason)))
      True
    }
    runtime_state.Upgrade(_, answer) -> {
      answer(Error(reason))
      True
    }
    runtime_state.Reload(id, _, _, reply)
    | runtime_state.ReloadDesired(id, _, reply) -> {
      process.send(
        reply,
        runtime_state.ApplyFailed(
          dict.get(state.sessions, id) |> option.from_result,
          reason,
        ),
      )
      True
    }
    runtime_state.Reattach(_, _, reply)
    | runtime_state.Reset(_, reply)
    | runtime_state.Forget(_, reply) -> {
      process.send(reply, Nil)
      True
    }
    runtime_state.Restart(_, answer) -> {
      answer(Error(reason))
      True
    }
    runtime_state.Delete(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.WhenPressed(answer) -> {
      answer(False)
      True
    }
    runtime_state.Peek(_, _, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.Prepare(_, _, answer) -> {
      answer(Error(python.Unavailable(reason)))
      True
    }
    _ -> refuse_observation(message, reason)
  }
}

fn refuse_observation(message: runtime_state.Message, reason: String) -> Bool {
  case message {
    runtime_state.ObserveComposition(_, _, reply) -> {
      process.send(reply, Error(session_catalog.Failed(reason)))
      True
    }
    runtime_state.ObserveCatalog(_, _, reply) -> {
      process.send(reply, Error(session_catalog.Failed(reason)))
      True
    }
    runtime_state.ObserveLoaded(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.Summaries(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.LinkedSummaries(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    _ -> False
  }
}

fn dispatch(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  case settling(state, message) {
    Some(id) ->
      continue(
        runtime_state.defer(state, id, case state.current {
          Some(ticket) -> runtime_state.Submitted(ticket, message)
          None -> message
        }),
      )
    None -> serve(state, message)
  }
}

/// The session a composition change targets while its kernel is booting,
/// attaching, or being swapped: the change waits for it (see `deferred`).
fn settling(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> Option(String) {
  case message {
    runtime_state.RequiredReset(id)
    | runtime_state.RequiredForget(id)
    | runtime_state.Open(id, ..)
    | runtime_state.Upgrade(id, ..)
    | runtime_state.Peek(id, ..)
    | runtime_state.Prepare(id, ..)
    | runtime_state.Reattach(id, ..)
    | runtime_state.Reset(id, ..)
    | runtime_state.Restart(id, ..)
    | runtime_state.Forget(id, ..)
    | runtime_state.Delete(id, ..) ->
      option_if(session_settling(state, id, waits_for_boot(message)), id)
    runtime_state.Reload(id, ..) | runtime_state.ReloadDesired(id, ..) ->
      option_if(reload_settling(state, id), id)
    _ -> None
  }
}

fn waits_for_boot(message: runtime_state.Message) -> Bool {
  case message {
    runtime_state.RequiredReset(..)
    | runtime_state.RequiredForget(..)
    | runtime_state.Reset(..)
    | runtime_state.Restart(..)
    | runtime_state.Forget(..)
    | runtime_state.Delete(..) -> True
    _ -> False
  }
}

fn session_settling(
  state: runtime_state.State,
  id: String,
  include_booting: Bool,
) -> Bool {
  runtime_state.discarding(state, id)
  || dict.has_key(state.stopping, id)
  || dict.has_key(state.deferred, id)
  || { include_booting && dict.has_key(state.booting, id) }
}

fn reload_settling(state: runtime_state.State, id: String) -> Bool {
  dict.has_key(state.booting, id)
  || dict.has_key(state.stopping, id)
  || dict.has_key(state.deferred, id)
}

fn option_if(when: Bool, value: a) -> Option(a) {
  use <- bool.guard(!when, None)
  Some(value)
}

fn serve(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  case message {
    runtime_state.FillSpares ->
      continue(boot.boot_next(runtime_state.State(..state, spare_retry: False)))
    runtime_state.SpareReady(ticket, result) ->
      continue(boot.spare_ready(state, ticket, result) |> boot.boot_next)
    runtime_state.SpareAbandoned(ticket) ->
      continue(boot.spare_abandoned(state, ticket) |> boot.boot_next)
    runtime_state.SpareStopped(ticket, spare, outcome) ->
      spare_stopped(state, ticket, spare, outcome)
    runtime_state.SpareAvailable(reply) -> {
      process.send(reply, list.any(state.spares, python.spare_current))
      continue(boot.boot_next(state))
    }
    runtime_state.WhenPressed(answer) -> {
      answer(boot.pressed(state))
      continue(state)
    }
    runtime_state.WantSpares -> request_spares(state)
    runtime_state.SparesQuiet ->
      continue(boot.spares_quiet(state) |> boot.boot_next)
    runtime_state.Open(id, cwd, answer) -> handle_open(state, id, cwd, answer)
    runtime_state.Composed(id, generation, prepared) ->
      continue(
        preparation.composed(state, id, generation, prepared) |> boot.boot_next,
      )
    runtime_state.Booted(id, generation, result) ->
      continue(
        preparation.booted(state, id, generation, result) |> boot.boot_next,
      )
    runtime_state.Upgrade(id, answer) ->
      continue(
        upgrade.start_kernel_upgrade(boot.invalidate_spares(state), id, answer)
        |> boot.boot_next,
      )
    runtime_state.UpgradedKernel(id, generation, previous, outcome, answer) ->
      continue(
        upgrade.kernel_upgraded(
          state,
          id,
          generation,
          previous,
          outcome,
          answer,
        )
        |> boot.boot_next,
      )
    runtime_state.Reload(id, cwd, change, reply) ->
      continue(
        reload.reload(boot.invalidate_spares(state), id, cwd, change, reply)
        |> boot.boot_next,
      )
    runtime_state.ReloadDesired(id, cwd, reply) ->
      continue(
        reload.start_desired_reload(
          boot.invalidate_spares(state),
          id,
          cwd,
          reply,
        )
        |> boot.boot_next,
      )
    runtime_state.Recomposed(id, generation, previous, outcome, reply) ->
      continue(
        reload.recomposed(state, id, generation, previous, outcome, reply)
        |> boot.boot_next,
      )
    runtime_state.ReloadFinished(id, generation, application, outcome) ->
      continue(
        reload.settle(state, id, generation, application, outcome)
        |> boot.boot_next,
      )
    runtime_state.ObserveComposition(home, id, reply) ->
      continue(
        runtime_state.State(
          ..state,
          waiting: list.append(state.waiting, [
            runtime_state.Observe(
              id,
              home,
              runtime_state.CompositionReply(reply),
              2,
              state.current,
            ),
          ]),
        )
        |> boot.boot_next,
      )
    runtime_state.ObserveCatalog(home, id, reply) ->
      continue(
        runtime_state.State(
          ..state,
          waiting: list.append(state.waiting, [
            runtime_state.Observe(
              id,
              home,
              runtime_state.CatalogReply(reply),
              2,
              state.current,
            ),
          ]),
        )
        |> boot.boot_next,
      )
    runtime_state.Observed(
      id,
      home,
      retries,
      captured,
      discovered,
      reply,
      observed,
    ) ->
      handle_observed(
        state,
        id,
        home,
        retries,
        captured,
        discovered,
        reply,
        observed,
      )
    runtime_state.ObserveLoaded(id, reply) -> {
      process.send(reply, observe_loaded_state(state, id))
      continue(state)
    }
    runtime_state.LoadedIDs(reply) -> {
      process.send(reply, dict.keys(state.compositions))
      continue(state)
    }
    runtime_state.HeldKernels(reply) -> {
      process.send(reply, dict.to_list(state.sessions))
      continue(state)
    }
    runtime_state.PeekPrompt(id, reply) -> {
      process.send(
        reply,
        dict.get(state.compositions, id)
          |> result.map(fn(cached) {
            Some(#(string.concat(cached.instructions), cached.context))
          })
          |> result.unwrap(None),
      )
      continue(state)
    }
    runtime_state.Summaries(id, reply) -> reply_summaries(state, id, reply)
    runtime_state.LinkedSummaries(ids, reply) ->
      reply_linked_summaries(state, ids, reply)
    runtime_state.Peek(id, cwd, reply) ->
      continue(preparation.peek(state, id, cwd, reply) |> boot.boot_next)
    runtime_state.Prepare(id, cwd, answer) ->
      continue(
        preparation.prepare_only(state, id, cwd, answer) |> boot.boot_next,
      )
    runtime_state.RequiredReset(id) | runtime_state.RequiredForget(id) ->
      begin_required_cleanup(state, message, id)
    runtime_state.Reset(id, reply) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.ResetKernel(reply))
        |> boot.boot_next,
      )
    runtime_state.Restart(id, answer) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.RestartKernel(answer))
        |> boot.boot_next,
      )
    runtime_state.Forget(id, reply) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.ForgetKernel(reply))
        |> boot.boot_next,
      )
    runtime_state.Delete(id, reply) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.DeleteKernel(reply))
        |> boot.boot_next,
      )
    runtime_state.Stopped(id, generation, outcome) ->
      continue(
        kernels.stopped(state, id, generation, outcome) |> boot.boot_next,
      )
    runtime_state.Stop(reply, deadline) ->
      begin_shutdown(state, reply, deadline)
    runtime_state.ShutdownComplete(reply, outcome) ->
      finish_shutdown(state, reply, outcome)
    runtime_state.Detach(reply) -> {
      process.send(reply, Nil)
      continue(runtime_state.State(..state, detaching: True) |> boot.boot_next)
    }
    runtime_state.Reattach(id, cwd, reply) ->
      continue(boot.reattach(state, id, cwd, reply) |> boot.boot_next)
    runtime_state.Reattached(id, generation, cached, result, reply) ->
      continue(
        boot.reattached(state, id, generation, cached, result, reply)
        |> boot.boot_next,
      )
    // The worker waits for `settled` so whatever its result carries always
    // has an owner: the runtime once handled, else the worker's own release.
    runtime_state.Finished(ticket, result, settled) ->
      settle_worker(state, ticket, result, settled)
    runtime_state.WorkerExited(down) -> worker_exited(state, down)
    runtime_state.AdmissionSnapshot(reply) -> {
      process.send(reply, admission.snapshot(state.admission))
      continue(state)
    }
    runtime_state.AdmissionStopped ->
      actor.stop_abnormal("runtime admission owner stopped")
    runtime_state.Submitted(..) | runtime_state.CancelSubmitted(..) ->
      handle(state, message)
    runtime_state.PreparationAbandoned(request) ->
      continue(boot.preparation_abandoned(state, request) |> boot.boot_next)
    runtime_state.BootAbandoned(id, generation, spare, reason) ->
      continue(
        boot.boot_abandoned(state, id, generation, spare, reason)
        |> boot.boot_next,
      )
    runtime_state.Abandoned(request, reason) ->
      continue(boot.abandoned(state, request, reason) |> boot.boot_next)
  }
}

fn spare_stopped(
  state: runtime_state.State,
  ticket: reference.Reference,
  spare: python.Spare,
  outcome: Result(Nil, String),
) -> actor.Next(runtime_state.State, a) {
  case outcome {
    Error(reason) -> log.warning("spare stop: " <> reason)
    Ok(_) -> Nil
  }
  continue(
    runtime_state.State(
      ..state,
      warming: dict.delete(state.warming, ticket),
      retired_spares: case outcome {
        Error(_) -> [spare, ..state.retired_spares]
        Ok(_) -> state.retired_spares
      },
    )
    |> boot.boot_next,
  )
}

fn request_spares(
  state: runtime_state.State,
) -> actor.Next(runtime_state.State, a) {
  case state.current {
    Some(ticket) -> admission.complete(ticket, fn() { Nil })
    None -> Nil
  }
  continue(boot.want_spares(state) |> boot.boot_next)
}

fn reply_summaries(
  state: runtime_state.State,
  id: String,
  reply: Subject(Result(List(extension.Summary), String)),
) -> actor.Next(runtime_state.State, a) {
  let installed = shared.read(state.installed)
  let composed = case
    dict.get(state.sessions, id),
    dict.get(state.compositions, id)
  {
    Ok(session), _ -> Some(session.composition)
    _, Ok(cached) -> Some(cached.composition)
    _, _ -> None
  }
  process.send(
    reply,
    selection.summaries(
      state.ledger,
      installed.extensions,
      installed.quarantined,
      installed.default_enabled,
      id,
      composed,
    ),
  )
  continue(state)
}

fn reply_linked_summaries(
  state: runtime_state.State,
  ids: List(String),
  reply: Subject(
    Result(List(#(String, List(fn(List(String)) -> String))), String),
  ),
) -> actor.Next(runtime_state.State, a) {
  let found =
    list.map(ids, fn(id) {
      let composed = case
        dict.get(state.sessions, id),
        dict.get(state.compositions, id)
      {
        Ok(session), _ -> [session.composition]
        _, Ok(cached) -> [cached.composition]
        _, _ -> []
      }
      #(id, list.flat_map(composed, selection.linked_summaries))
    })
  process.send(reply, Ok(found))
  continue(state)
}

fn begin_required_cleanup(
  state: runtime_state.State,
  message: runtime_state.Message,
  id: String,
) -> actor.Next(runtime_state.State, a) {
  case state.current {
    Some(ticket) -> {
      let action = case message {
        runtime_state.RequiredReset(_) -> runtime_state.ResetOwned(ticket)
        _ -> runtime_state.ForgetOwned(ticket)
      }
      continue(kernels.begin_stop(state, id, action) |> boot.boot_next)
    }
    None -> {
      log.warning(
        "required runtime cleanup arrived without an admission ticket for "
        <> id,
      )
      continue(state)
    }
  }
}

fn begin_shutdown(
  state: runtime_state.State,
  reply: Subject(runtime_state.StopAnswer),
  deadline: Int,
) -> actor.Next(runtime_state.State, a) {
  case state.shutdown {
    None ->
      continue(
        runtime_state.State(
          ..state,
          shutdown: Some(runtime_state.ShutdownRequest(
            reply,
            runtime_state.stop_deadline(deadline),
          )),
        )
        |> boot.boot_next,
      )
    // A later stop joins the shutdown under the earlier of the two
    // deadlines, which the shutdown worker reads at each wait.
    Some(request) -> {
      runtime_state.tighten(request.deadline, deadline)
      continue(
        runtime_state.State(..state, shutdown_waiters: [
          reply,
          ..state.shutdown_waiters
        ]),
      )
    }
  }
}

fn finish_shutdown(
  state: runtime_state.State,
  reply: Subject(runtime_state.StopAnswer),
  outcome: Result(Nil, String),
) -> actor.Next(runtime_state.State, a) {
  case outcome {
    Error(reason) -> log.warning("runtime stop: " <> reason)
    Ok(_) -> Nil
  }
  // Released before anyone hears the answer: a caller that has it may
  // rely on the extensions being gone. One that gave up waiting still
  // gets them released, here or by the watcher if the actor crashes.
  shared.release(state.installed)
  let answer = runtime_state.RuntimeStopped(outcome)
  process.send(reply, answer)
  list.each(state.shutdown_waiters, process.send(_, answer))
  actor.stop()
}

fn settle_worker(
  state: runtime_state.State,
  ticket: reference.Reference,
  result: runtime_state.Message,
  settled: Subject(Nil),
) -> actor.Next(runtime_state.State, a) {
  case boot.finish(state, ticket, result) {
    Ok(state) -> {
      let next = serve(state, result)
      process.send(settled, Nil)
      next
    }
    Error(Nil) -> {
      process.send(settled, Nil)
      continue(state)
    }
  }
}

fn worker_exited(
  state: runtime_state.State,
  down: process.Down,
) -> actor.Next(runtime_state.State, a) {
  case boot.exited(state, down) {
    Ok(#(state, abandoned)) -> serve(state, abandoned)
    Error(Nil) -> continue(state)
  }
}

pub fn tools(prepared: Prepared) -> List(types.Tool) {
  composition.definitions(prepared.composition)
}

fn tool_call(
  runtime: Runtime,
  session: Session,
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> Result(#(extension.Tool, extension.Context), Nil) {
  composition.tool(session.composition, call.name)
  |> result.map(fn(tool) {
    #(
      tool,
      extension.Context(
        session.id,
        session.kernel,
        call.id,
        session.cwd,
        images,
        clip_room,
        extension.unscoped(runtime.ledger),
      ),
    )
  })
}

pub fn invoke(
  runtime: Runtime,
  session: Session,
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> Result(#(types.Input, Bool), String) {
  use _ <- result.try(owned_by(runtime, session.owner))
  case tool_call(runtime, session, call, images, clip_room) {
    Error(_) ->
      Ok(#(
        refusal(
          call,
          "no such tool; every capability is exposed through the python kernel, so call it inside a python cell",
        ),
        True,
      ))
    Ok(#(tool, context)) ->
      case extension.invoke(tool, context, call.arguments) {
        Ok(output) ->
          Ok(#(
            types.ToolOutput(call.id, output.text, output.images),
            output.failed,
          ))
        // A refusal is this call's answer; only `Fatal` ends the turn.
        Error(extension.Refused(message)) -> Ok(#(refusal(call, message), True))
        Error(extension.Fatal(message)) -> Error(message)
      }
  }
}

/// `call` as the python cell it stands for when it names a kernel binding
/// (`files.find`, `web_search`) and no tool: models trained on native tools
/// call the bindings directly. Any other call comes back unchanged.
pub fn as_cell(prepared: Prepared, call: types.ToolCall) -> types.ToolCall {
  let declared = fn(name) {
    composition.definitions(prepared.composition)
    |> list.any(fn(tool) { tool.name == name })
  }
  case !declared(call.name) && declared(cell_tool.name) && binding(call.name) {
    False -> call
    True -> {
      let code = json.object([#("code", json.string(binding_cell(call)))])
      types.ToolCall(
        ..call,
        name: cell_tool.name,
        arguments: json.to_string(code),
      )
    }
  }
}

/// A dotted Python name of at most three ASCII identifiers.
fn binding(name: String) -> Bool {
  let parts = string.split(name, ".")
  list.length(parts) <= 3 && list.all(parts, identifier)
}

fn identifier(part: String) -> Bool {
  case list.map(string.to_utf_codepoints(part), string.utf_codepoint_to_int) {
    [] -> False
    [first, ..] as codes ->
      { first < 0x30 || first > 0x39 } && list.all(codes, identifier_code)
  }
}

fn identifier_code(code: Int) -> Bool {
  code == 0x5f
  || { code >= 0x30 && code <= 0x39 }
  || { code >= 0x41 && code <= 0x5a }
  || { code >= 0x61 && code <= 0x7a }
}

/// Calls the binding with the call's JSON arguments as keywords and awaits
/// what it returns when that is awaitable. A JSON string is a Python literal.
fn binding_cell(call: types.ToolCall) -> String {
  let arguments = case string.trim(call.arguments) {
    "" -> "{}"
    arguments -> arguments
  }
  "__albedo_value = "
  <> call.name
  <> "(**__import__('json').loads("
  <> json.to_string(json.string(arguments))
  <> "))\n"
  <> "(await __albedo_value) if __import__('inspect').isawaitable(__albedo_value)"
  <> " else __albedo_value"
}

/// One refused call's answer, in the JSON shape tools report errors in.
fn refusal(call: types.ToolCall, message: String) -> types.Input {
  types.ToolOutput(
    call.id,
    json.to_string(json.object([#("error", json.string(message))])),
    [],
  )
}

/// The answers for the calls a crash cut off, in order. The kernel's claims
/// share one deadline, which bounds how long the turn's opening waits.
pub fn recover_all(
  runtime: Runtime,
  session: Session,
  calls: List(types.ToolCall),
  images: types.ImageLimits,
  clip_room: Int,
) -> List(#(types.Input, Bool)) {
  case calls {
    [] -> []
    _ -> {
      python.open_claims(session.kernel)
      list.map(calls, recover(runtime, session, _, images, clip_room))
    }
  }
}

fn recover(
  runtime: Runtime,
  session: Session,
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> #(types.Input, Bool) {
  let saved = case tool_call(runtime, session, call, images, clip_room) {
    Ok(#(tool, context)) -> extension.recover(tool, context)
    Error(_) -> None
  }
  case saved {
    Some(output) -> #(
      types.ToolOutput(call.id, output.text, output.images),
      output.failed,
    )
    None -> #(
      types.ToolOutput(
        call.id,
        "execution interrupted; outcome unknown. Inspect effects before any retry.",
        [],
      ),
      True,
    )
  }
}

pub fn instructions(prepared: Prepared) -> String {
  string.concat(prepared.instructions)
}

/// Asks every hook this session composed about one step of its turn.
pub fn hook(prepared: Prepared, event: hook.Event) -> hook.Answer {
  hook.ask(
    composition.hooks(prepared.composition, prepared.id, prepared.cwd),
    event,
  )
}

/// Gets the durable answer recorders from the active turn's composition.
pub fn external_answer_recorders(
  prepared: Prepared,
) -> List(
  fn(sqlight.Connection, extension.ExternalAnswer) -> Result(Nil, String),
) {
  composition.extensions(prepared.composition)
  |> list.flat_map(extension_answer_recorders)
}

fn extension_answer_recorders(
  owner: extension.Extension,
) -> List(
  fn(sqlight.Connection, extension.ExternalAnswer) -> Result(Nil, String),
) {
  let name = owner.name
  list.filter_map(owner.plugins, fn(plugin) {
    case plugin {
      extension.ExternalAnswerPlugin(record) ->
        Ok(fn(conn, answer) {
          albedo_protect.guarded(fn() { record(conn, answer) })
          |> result.map_error(fn(error) {
            "extension " <> name <> " could not record its answer: " <> error
          })
        })
      _ -> Error(Nil)
    }
  })
}

fn handle_open(
  state: runtime_state.State,
  id: String,
  cwd: String,
  answer: fn(Result(Session, python.Error)) -> Nil,
) -> actor.Next(runtime_state.State, a) {
  case dict.get(state.sessions, id), dict.get(state.booting, id) {
    Ok(session), _ ->
      case session.cwd == cwd, python.alive(session.kernel) {
        False, _ -> {
          answer(
            Error(python.Invalid(
              "session workspace differs; reset explicitly to change it",
            )),
          )
          continue(state)
        }
        _, False -> {
          answer(Error(python.Lost))
          continue(state)
        }
        True, True ->
          case runtime_state.upgradable(session) {
            True ->
              continue(
                upgrade.start_upgrade(state, id, session, answer)
                |> boot.boot_next,
              )
            False -> {
              answer(Ok(session))
              continue(runtime_state.holding(
                state,
                id,
                runtime_state.handed_out(session),
              ))
            }
          }
      }
    // Already on its way: wait with everyone else.
    Error(_), Ok(runtime_state.Booting(generation, waiters)) -> {
      runtime_state.bind_current(state, id, generation)
      continue(
        runtime_state.State(
          ..state,
          booting: dict.insert(
            state.booting,
            id,
            runtime_state.Booting(generation, [
              runtime_state.waiter(state, answer),
              ..waiters
            ]),
          ),
        ),
      )
    }
    Error(_), Error(_) -> {
      let generation = reference.new()
      let state =
        runtime_state.admit(state, id, generation, [
          runtime_state.waiter(state, answer),
        ])
      let state = case dict.get(state.compositions, id) {
        Ok(cached) if cached.cwd == cwd ->
          runtime_state.State(
            ..state,
            waiting: list.append(state.waiting, [
              runtime_state.BootKernel(id, generation, cached),
            ]),
          )
        _ ->
          preparation.prepare(
            state,
            id,
            cwd,
            generation,
            runtime_state.CommandsOrOpen,
          )
      }
      continue(boot.boot_next(state))
    }
  }
}

fn handle_observed(
  state: runtime_state.State,
  id: String,
  home: String,
  retries: Int,
  captured: Option(runtime_state.Cached),
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
  reply: runtime_state.ObservationReply,
  observed: runtime_state.ObservationResult,
) -> actor.Next(runtime_state.State, a) {
  let state = runtime_state.State(..state, observing: state.observing - 1)
  let wanted = case requests.observation_ticket(state, reply) {
    Some(ticket) -> admission.live(ticket)
    None -> True
  }
  use <- bool.lazy_guard(when: !wanted, return: fn() {
    continue(boot.boot_next(state))
  })
  let failure = observation_failure(state, id, captured, discovered)
  // An ordinary reload may settle between capture and completion. Retry
  // fresh work through admission; never publish the superseded result.
  let stale = case failure {
    Some(session_catalog.Superseded(_)) -> True
    _ -> False
  }
  use <- bool.lazy_guard(when: stale && retries > 0, return: fn() {
    continue(
      runtime_state.State(
        ..state,
        waiting: list.append(state.waiting, [
          runtime_state.Observe(
            id,
            home,
            reply,
            retries - 1,
            requests.observation_ticket(state, reply),
          ),
        ]),
      )
      |> boot.boot_next,
    )
  })
  let state = case failure, discovered {
    None, Ok(value) ->
      runtime_state.State(
        ..state,
        desired: dict.insert(state.desired, id, value),
      )
    _, _ -> state
  }
  deliver_observation(reply, observed, failure)
  continue(boot.boot_next(state))
}

fn observation_failure(
  state: runtime_state.State,
  id: String,
  captured: Option(runtime_state.Cached),
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
) -> Option(session_catalog.Failure) {
  case dict.get(state.compositions, id) |> option.from_result {
    current if current != captured ->
      Some(session_catalog.Superseded(session_catalog.LoadedComposition))
    _ ->
      case discovered {
        Error(reason) -> Some(reason)
        Ok(_) -> None
      }
  }
}

fn deliver_observation(
  reply: runtime_state.ObservationReply,
  observed: runtime_state.ObservationResult,
  failure: Option(session_catalog.Failure),
) -> Nil {
  case reply, observed {
    runtime_state.CompositionReply(reply),
      runtime_state.CompositionResult(value)
    ->
      process.send(reply, case failure {
        Some(reason) -> Error(reason)
        None -> value
      })
    runtime_state.CatalogReply(reply), runtime_state.CatalogResult(value) ->
      process.send(reply, catalog_observation_reply(value, failure))
    _, _ -> Nil
  }
}

fn catalog_observation_reply(
  value: Result(CatalogObservation, session_catalog.Failure),
  failure: Option(session_catalog.Failure),
) -> Result(CatalogObservation, session_catalog.Failure) {
  case failure {
    Some(session_catalog.Superseded(session_catalog.LoadedComposition))
    | Some(session_catalog.SessionMissing) ->
      Error(option.unwrap(failure, session_catalog.SessionMissing))
    // A desired-read failure must retain available loaded commands.
    Some(reason) ->
      case value {
        Ok(value) ->
          Ok(
            runtime_state.CatalogObservation(..value, discovery: Error(reason)),
          )
        Error(_) -> Error(reason)
      }
    None -> value
  }
}

fn observe_loaded_state(
  state: runtime_state.State,
  id: String,
) -> Result(LoadedObservation, String) {
  let revision =
    dict.get(state.compositions, id)
    |> option.from_result
    |> option.then(fn(cached) { cached.loaded_revision })
  use #(kernel, lost) <- result.try(observe_loaded_kernel(state, id))
  use recorded <- result.try(case kernel {
    Some(_) -> Ok(None)
    None -> link.lookup(state.ledger, id)
  })
  let phase =
    loaded_kernel_phase(dict.has_key(state.booting, id), kernel, lost, recorded)
  Ok(runtime_state.LoadedObservation(
    revision,
    kernel,
    phase,
    option.map(recorded, fn(record) { record.kernel }),
  ))
}

fn observe_loaded_kernel(
  state: runtime_state.State,
  id: String,
) -> Result(#(Option(python.Observation), Bool), String) {
  case dict.get(state.sessions, id) {
    Error(_) -> Ok(#(None, False))
    Ok(current) ->
      case python.observation(current.kernel) {
        Ok(observed) -> Ok(#(Some(observed), False))
        Error(_) ->
          case python.alive(current.kernel) {
            False -> Ok(#(None, True))
            True -> Error("loaded kernel observation is unavailable")
          }
      }
  }
}

fn loaded_kernel_phase(
  booting: Bool,
  kernel: Option(python.Observation),
  lost: Bool,
  recorded: Option(link.Record),
) -> runtime_state.KernelState {
  case booting, kernel, lost, recorded {
    True, _, _, _ -> runtime_state.KernelBooting
    False, Some(observed), _, _ ->
      case observed.linked {
        True -> runtime_state.KernelAttached
        False -> runtime_state.KernelReattaching
      }
    False, None, True, _ -> runtime_state.KernelLost
    False, None, False, Some(_) -> runtime_state.KernelLost
    False, None, False, None -> runtime_state.NoKernel
  }
}

/// Tells every extension this session composed about one of its events.
pub fn observe(
  prepared: Prepared,
  handle: extension.Session,
  event: extension.SessionEvent,
) -> Nil {
  list.each(composition.observers(prepared.composition), fn(observe) {
    observe(handle, event)
  })
}

pub fn compaction_name(prepared: Prepared) -> Option(String) {
  extension.compaction(composition.extensions(prepared.composition))
  |> option.map(fn(strategy) { strategy.name })
}

/// Compaction sees only durable conversation. Extension context belongs to the
/// system instructions, not the request history or durable transcript.
pub fn prepare_history_with(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(types.Input),
) -> Result(List(types.Input), String) {
  prepare_view_scoped(
    runtime,
    prepared,
    model,
    model,
    None,
    instructions,
    summarize,
    history,
    False,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    None,
  )
  |> result.map(fn(prepared) { prepared.inputs })
}

/// Whether the provider's catalog, or models.dev behind it, says the model
/// takes no images. A model no catalog describes is given the benefit of the
/// doubt, as it was before any catalog knew of it.
fn reads_text_only(info: Option(extension.ModelInfo)) -> Bool {
  case info {
    Some(info) ->
      info.input_modalities != []
      && !list.contains(info.input_modalities, "image")
    None -> False
  }
}

/// The model's catalogued output ceiling, or `extension.output_fallback`
/// without one, filled into every request that names no limit, so no wire
/// falls back to a default of its own; `extension.output_limit` clamps it to
/// the room the window leaves.
fn with_output_ceiling(
  upstream: extension.Upstream,
  info: Option(extension.ModelInfo),
) -> extension.Upstream {
  case upstream.output {
    extension.NoCeiling -> {
      let window = option.then(info, selection.raised_window)
      let output = case info {
        Some(extension.ModelInfo(max_output_tokens: Some(tokens), ..) as info) ->
          extension.ModelCeiling(tokens, window, catalogued(info))
        _ -> extension.FallbackCeiling(window)
      }
      let ceiled = extension.Upstream(..upstream, output:)
      extension.Upstream(..ceiled, stream: fn(request, on_event) {
        upstream.stream(extension.as_sent(ceiled, request), on_event)
      })
    }
    _ -> upstream
  }
}

/// Where a catalogued fact came from, as `/context` names it.
fn catalogued(info: extension.ModelInfo) -> String {
  case info.provider {
    "" -> info.source
    provider -> provider <> " " <> info.source
  }
}

/// The extensions enabled with no session override: what services run with.
pub fn global(runtime: Runtime) -> Result(List(extension.Extension), String) {
  let installed = shared.read(runtime.installed)
  let selected =
    selection.select(
      installed.extensions,
      selection.resolved_defaults(
        installed.extensions,
        installed.default_enabled,
      ),
      [],
    )
  use _ <- result.try(selection.validate_selection(selected))
  Ok(selected)
}

/// The extensions a session runs: its saved selection over the installed set.
fn enabled_for(
  runtime: Runtime,
  session: String,
) -> Result(List(extension.Extension), String) {
  let installed = shared.read(runtime.installed)
  selection.enabled(
    runtime.ledger,
    installed.extensions,
    installed.default_enabled,
    session,
  )
}

/// Publishes the global extension defaults `extensions.json` resolves to
/// when SQLite holds others, as after a hand edit of the file. Cheap when
/// they agree: one reader query and no lock.
pub fn reconcile_defaults(runtime: Runtime) -> Result(Nil, String) {
  let installed = shared.read(runtime.installed)
  selection.reconcile_defaults(
    runtime.ledger,
    installed.extensions,
    installed.default_enabled,
  )
  |> result.replace(Nil)
}

/// Immutable declarations are safe to inspect under a settings owner lock;
/// they do not call the composition actor or read mutable configuration.
pub fn installed(runtime: Runtime) -> List(extension.Extension) {
  shared.read(runtime.installed).extensions
}

/// The harness base every composition puts ahead of its selection.
pub fn base(runtime: Runtime) -> extension.Extension {
  shared.read(runtime.installed).base
}

/// The key environment lookups of every declared extension, quarantined ones
/// included. Pass it to every reader of key accounts: environment discovery
/// asks nothing else for the variables a catalog names.
pub fn key_environment(runtime: Runtime) -> KeyEnvironment {
  shared.read(runtime.installed).keys
}

pub fn quarantined(runtime: Runtime) -> List(extension.Quarantined) {
  shared.read(runtime.installed).quarantined
}

/// The history and workspace followers of every declared extension,
/// quarantined ones included, in registry order.
pub fn followers(runtime: Runtime) -> List(follow.Follower) {
  shared.read(runtime.installed).followers
}

/// The due-schedule readers of every declared extension, quarantined ones
/// included, in registry order.
pub fn schedules(
  runtime: Runtime,
) -> List(fn(store.Store, Int) -> Result(List(extension.Due), String)) {
  shared.read(runtime.installed).schedules
}

pub fn base_defaults(runtime: Runtime) -> List(String) {
  shared.read(runtime.installed).default_enabled
}

/// Refetch the model catalogs this session enables and every saved profile's
/// model list, on the caller's process.
pub fn reload_catalogs(
  runtime: Runtime,
  id: String,
) -> Result(List(#(String, Result(Nil, String))), String) {
  use enabled <- result.map(enabled_for(runtime, id))
  let home = settings.home()
  let profiles =
    configuration.providers(home)
    |> result.unwrap([])
    |> list.map(fn(profile) {
      let endpoint =
        configuration.settings(
          home,
          profile.name,
          decode.optional_field("baseUrl", "", decode.string, decode.success),
        )
        |> result.unwrap("")
        |> extension.clean_endpoint
      #(profile.extension, endpoint)
    })
  extension.reload_catalogs(enabled, profiles, key_environment(runtime))
}

pub fn logins(runtime: Runtime) -> List(oauth.Login) {
  extension.logins(installed(runtime))
}

pub fn model_names(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
) -> List(String) {
  extension.provider_model_names(
    installed(runtime),
    provider,
    endpoint,
    key_environment(runtime),
  )
}

/// Whether `model_names` answers without waiting on a first fetch.
pub fn model_names_ready(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
) -> Bool {
  extension.provider_model_names_ready(
    installed(runtime),
    provider,
    endpoint,
    key_environment(runtime),
  )
}

/// One model a provider lists, with what the catalog knows about it.
pub type ListedModel {
  ListedModel(
    id: String,
    info: Option(extension.ModelInfo),
    efforts: List(types.Effort),
  )
}

pub fn listed_models(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
) -> List(ListedModel) {
  let enabled = global(runtime) |> result.unwrap([])
  model_names(runtime, provider, endpoint)
  |> list.map(fn(id) {
    let info = extension.model_info(enabled, provider, id, endpoint)
    let efforts =
      info
      |> option.map(fn(i) { i.efforts })
      |> option.unwrap([])
    ListedModel(id, info, efforts)
  })
}

/// The reasoning efforts the catalog publishes for a model the extension
/// named `provider` serves at `endpoint`.
fn model_efforts(
  runtime: Runtime,
  provider: String,
  model: String,
  endpoint: Option(String),
) -> List(types.Effort) {
  global(runtime)
  |> result.unwrap([])
  |> extension.model_info(provider, model, endpoint)
  |> option.map(fn(info) { info.efforts })
  |> option.unwrap([])
}

/// Provider/account-specific fast capability, without preparing a session kernel.
pub fn fast_mode(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
  effort: Option(String),
) -> extension.FastMode {
  case
    resolve_effort(runtime, home, profile, provider, model, effort),
    enabled_for(runtime, session)
  {
    Error(error), _ -> extension.FastUnknown(effort_error_text(error))
    _, Error(error) -> extension.FastUnknown(error)
    Ok(effort), Ok(selected) ->
      extension.fast_mode(
        selected,
        extension.ModelContext(
          home,
          session,
          profile,
          provider,
          model,
          protocol,
          effort,
          False,
          None,
          key_environment(runtime),
          extension.unscoped(ledger(runtime)),
        ),
      )
  }
}

/// Resolve one account/bearer capability snapshot for a whole model-list request.
/// Missing metadata is None (unknown), not an unsupported model.
pub fn cyber_catalog(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  protocol: types.Protocol,
) -> Result(List(#(String, Option(Bool))), String) {
  use selected <- result.try(enabled_for(runtime, session))
  extension.cyber_catalog(
    selected,
    extension.ModelContext(
      home,
      session,
      profile,
      provider,
      "",
      protocol,
      None,
      False,
      None,
      key_environment(runtime),
      extension.unscoped(ledger(runtime)),
    ),
  )
}

/// Check account-specific Blue advertisement without starting a kernel.
pub fn cyber_access(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
) -> Result(Bool, String) {
  use selected <- result.try(enabled_for(runtime, session))
  extension.cyber_access(
    selected,
    extension.ModelContext(
      home,
      session,
      profile,
      provider,
      model,
      protocol,
      None,
      False,
      None,
      key_environment(runtime),
      extension.unscoped(ledger(runtime)),
    ),
  )
}

/// The base url a saved profile names for its provider.
fn profile_endpoint(home: String, profile: String) -> Option(String) {
  configuration.settings(
    home,
    profile,
    decode.optional_field("baseUrl", "", decode.string, decode.success),
  )
  |> result.unwrap("")
  |> extension.clean_endpoint
}

pub fn profile_efforts(
  runtime: Runtime,
  home: String,
  profile: String,
  provider: String,
  model: String,
) -> List(types.Effort) {
  let saved = configuration.settings(home, profile, decode.dynamic)
  efforts_for(runtime, profile, provider, saved, model)
}

/// Bind one saved-settings snapshot to the model listing.
pub fn profile_efforts_reader(
  runtime: Runtime,
  home: String,
  snapshot: Option(Dict(String, decode.Dynamic)),
) -> fn(String, String) -> List(types.Effort) {
  let saved = case snapshot {
    Some(saved) -> saved
    None ->
      configuration.every_settings(home, decode.dynamic)
      |> result.unwrap(dict.new())
      |> dict.to_list
      |> list.filter_map(fn(pair) {
        pair.1 |> result.map(fn(settings) { #(pair.0, settings) })
      })
      |> dict.from_list
  }
  fn(profile, model) {
    let settings = dict.get(saved, profile) |> result.replace_error("")
    let provider =
      settings
      |> result.map(saved_extension)
      |> result.unwrap(configuration.default_extension())
    efforts_for(runtime, profile, provider, settings, model)
  }
}

fn efforts_for(
  runtime: Runtime,
  profile: String,
  provider: String,
  settings: Result(decode.Dynamic, String),
  model: String,
) -> List(types.Effort) {
  case effort_override(runtime, profile, provider, settings, model) {
    Some(efforts) -> efforts
    None ->
      model_efforts(
        runtime,
        provider,
        model,
        settings
          |> result.map(saved_endpoint)
          |> result.unwrap("")
          |> extension.clean_endpoint,
      )
  }
}

fn saved_endpoint(settings: decode.Dynamic) -> String {
  decode.run(
    settings,
    decode.optional_field("baseUrl", "", decode.string, decode.success),
  )
  |> result.unwrap("")
}

fn saved_extension(settings: decode.Dynamic) -> String {
  decode.run(
    settings,
    decode.optional_field(
      "extension",
      configuration.default_extension(),
      decode.string,
      decode.success,
    ),
  )
  |> result.unwrap(configuration.default_extension())
}

/// The efforts the installed extension named by a saved profile allows.
pub fn profile_effort_override(
  runtime: Runtime,
  home: String,
  profile: String,
  model: String,
) -> option.Option(List(types.Effort)) {
  let saved = configuration.settings(home, profile, decode.dynamic)
  let provider =
    saved
    |> result.map(saved_extension)
    |> result.unwrap(configuration.default_extension())
  effort_override(runtime, profile, provider, saved, model)
}

fn effort_override(
  runtime: Runtime,
  profile: String,
  provider: String,
  settings: Result(decode.Dynamic, String),
  model: String,
) -> option.Option(List(types.Effort)) {
  installed(runtime)
  |> extension.profile_model(provider)
  |> option.then(fn(rules) {
    case
      settings
      |> result.try(fn(settings) {
        configuration.decode_saved(profile, settings)
        |> result.map_error(configuration.explain)
      })
    {
      Ok(saved) -> rules.efforts(saved, model)
      Error(_) -> Some([])
    }
  })
}

/// Why saved reasoning intent cannot be resolved.
pub type EffortError {
  /// The profile's saved effort is not one this model takes.
  SavedEffortUnsupported
  /// The choice names no reasoning effort.
  EffortUnknown(String)
  EffortProfile(configuration.Failure)
}

pub fn effort_error_text(error: EffortError) -> String {
  case error {
    SavedEffortUnsupported ->
      "saved profile effort is unsupported by this model"
    EffortUnknown(level) -> "unsupported reasoning effort: " <> level
    EffortProfile(failure) -> configuration.explain(failure)
  }
}

/// Resolve saved reasoning intent at the provider boundary: a saved level
/// becomes the effort requests ask for. Null retains legacy omission; reserved
/// choices never reach a provider encoder.
pub fn resolve_effort(
  runtime: Runtime,
  home: String,
  profile: String,
  provider: String,
  model: String,
  choice: Option(String),
) -> Result(Option(types.Effort), EffortError) {
  use configured <- result.try(case profile {
    "" -> Ok(None)
    _ ->
      configuration.named(home, profile)
      |> result.map(fn(p) { p.effort })
      |> result.map_error(EffortProfile)
  })
  decide_effort(
    choice,
    configured,
    fn() { profile_efforts(runtime, home, profile, provider, model) },
    fn() {
      let endpoint = case profile {
        "" -> None
        _ ->
          configuration.settings(home, profile, {
            use url <- decode.optional_field("baseUrl", "", decode.string)
            decode.success(url)
          })
          |> result.unwrap("")
          |> extension.clean_endpoint
      }
      let info =
        global(runtime)
        |> result.unwrap([])
        |> extension.model_info(provider, model, endpoint)
      option.then(info, fn(info) {
        option.then(info.default_effort, fn(level) {
          case
            info.default_effort_source == "albedo"
            || list.contains(info.efforts, level)
          {
            True -> Some(level)
            False -> None
          }
        })
      })
    },
    provider,
  )
}

/// The effort requests ask for, from the session's saved `choice` and its
/// profile's `configured` effort. `inherit` takes the profile's, which must
/// be one the model `supported` lists; `default` takes the catalog's
/// default for the model, or none; a level asks for itself; and a legacy
/// null omits the effort, except that Codex sessions saved before intents
/// keep the medium they were encoded as. `supported` and `catalog_default`
/// are read only when the choice needs them.
pub fn decide_effort(
  choice: Option(String),
  configured: Option(String),
  supported: fn() -> List(types.Effort),
  catalog_default: fn() -> Option(types.Effort),
  provider: String,
) -> Result(Option(types.Effort), EffortError) {
  use _ <- result.try(validate_inherited_effort(choice, configured, supported))
  case resolve_effort_choice(choice, configured) {
    Some("default") -> Ok(catalog_default())
    // Codex historically encoded null as medium. Keep old saved sessions stable.
    None if provider == "codex" -> Ok(Some(types.Medium))
    None -> Ok(None)
    Some(level) ->
      types.parse_effort(level)
      |> result.map(Some)
      |> result.replace_error(EffortUnknown(level))
  }
}

fn validate_inherited_effort(
  choice: Option(String),
  configured: Option(String),
  supported: fn() -> List(types.Effort),
) -> Result(Nil, EffortError) {
  case choice, configured {
    Some("inherit"), Some(level) if level != "default" && level != "inherit" ->
      case
        types.parse_effort(level) |> result.map(list.contains(supported(), _))
      {
        Ok(True) -> Ok(Nil)
        _ -> Error(SavedEffortUnsupported)
      }
    _, _ -> Ok(Nil)
  }
}

fn resolve_effort_choice(
  choice: Option(String),
  configured: Option(String),
) -> Option(String) {
  case choice, configured {
    Some("inherit"), Some("inherit") | Some("inherit"), None -> Some("default")
    Some("inherit"), value -> value
    value, _ -> value
  }
}

pub type UpstreamError {
  Profile(configuration.Failure)
  FastUnavailable(String)
  FastUnknown(String)
  Other(String)
}

pub fn upstream_error_text(error: UpstreamError) -> String {
  case error {
    Profile(failure) -> configuration.explain(failure)
    FastUnavailable(reason) -> "fast mode unavailable: " <> reason
    FastUnknown(reason) -> "cannot verify fast mode: " <> reason
    Other(reason) -> reason
  }
}

pub fn upstream(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
  effort: Option(String),
  fast: Bool,
  cyber_access: Option(String),
) -> Result(extension.Upstream, UpstreamError) {
  use edge <- result.try(case profile {
    "" -> Ok(None)
    _ ->
      configuration.named(home, profile)
      |> result.map(fn(profile) { profile.image_edge })
      |> result.map_error(Profile)
  })
  use effort <- result.try(
    resolve_effort(runtime, home, profile, provider, model, effort)
    |> result.map_error(fn(error) {
      case error {
        SavedEffortUnsupported | EffortUnknown(_) ->
          Other(effort_error_text(error))
        EffortProfile(failure) -> Profile(failure)
      }
    }),
  )
  use selected <- result.try(
    enabled_for(runtime, session) |> result.map_error(Other),
  )
  let context =
    extension.ModelContext(
      home,
      session,
      profile,
      provider,
      model,
      protocol,
      effort,
      fast,
      cyber_access,
      key_environment(runtime),
      extension.unscoped(ledger(runtime)),
    )
  use _ <- result.try(case fast {
    False -> Ok(Nil)
    True ->
      case extension.fast_mode(selected, context) {
        extension.FastAvailable(_, _) -> Ok(Nil)
        extension.FastUnavailable(reason) -> Error(FastUnavailable(reason))
        extension.FastUnknown(reason) -> Error(FastUnknown(reason))
      }
  })
  use _ <- result.try(case cyber_access {
    None -> Ok(Nil)
    Some("daybreak_blue") -> Ok(Nil)
    Some(_) -> Error(Other("unsupported cyber_access"))
  })
  use upstream <- result.map(
    extension.upstream(selected, context, profile_endpoint(home, profile))
    |> result.map_error(Other),
  )
  let info =
    extension.model_info(
      selected,
      provider,
      model,
      extension.clean_endpoint(upstream.endpoint),
    )
  let upstream =
    extension.Upstream(..upstream, resolved_effort: effort, model_info: info)
  let upstream = with_output_ceiling(upstream, info)
  let upstream = case reads_text_only(info) {
    True ->
      extension.Upstream(
        ..upstream,
        images: types.ImageLimits(..upstream.images, max_images: Some(0)),
      )
    False -> upstream
  }
  let upstream =
    extension.Upstream(
      ..upstream,
      images: types.ImageLimits(
        ..upstream.images,
        media: read_media(
          info,
          upstream.images.media,
          upstream.endpoint <> "\n" <> model,
        ),
        clip_budget: int.min(
          upstream.images.clip_budget,
          types.request_clip_budget,
        ),
        max_clip_bytes: int.min(
          upstream.images.max_clip_bytes,
          types.max_clip_bytes,
        ),
        fidelity: media_facts.fidelity(
          provider,
          upstream.endpoint,
          model,
          upstream.images.frame_rate,
        ),
      ),
    )
  let upstream = case edge {
    None -> upstream
    Some(edge) ->
      extension.Upstream(
        ..upstream,
        images: types.ImageLimits(
          ..upstream.images,
          max_edge: int.min(edge, upstream.images.max_edge),
        ),
      )
  }
  readable_requests(upstream, ledger(runtime))
}

/// a model missing from the catalog keeps its last clip types, not none.
fn read_media(
  info: Option(extension.ModelInfo),
  media: List(String),
  route: String,
) -> List(String) {
  case info {
    None | Some(extension.ModelInfo(input_modalities: [], ..)) ->
      memo.get(media_read(), route)
      |> result.unwrap([])
      |> list.filter(list.contains(media, _))
    Some(info) -> {
      let read =
        list.filter(media, fn(mime) {
          case mime {
            "audio/" <> _ -> list.contains(info.input_modalities, "audio")
            "video/" <> _ -> list.contains(info.input_modalities, "video")
            _ -> False
          }
        })
      memo.put_for(media_read(), route, read, media_read_ms)
      read
    }
  }
}

fn media_read() -> memo.Memo(List(String)) {
  memo.new("runtime/media_read", decode.list(decode.string))
}

/// longer than a model can stay out of the catalog.
const media_read_ms = 604_800_000

/// admission keeps history within the clip budget. this trim is only a backstop.
fn readable_requests(
  upstream: extension.Upstream,
  ledger: store.Store,
) -> extension.Upstream {
  let limits = upstream.images
  let readable = fn(request: types.Request) {
    let input =
      request.input
      |> list.map(types.readable_input(limits, _))
      |> media_copies.apply(ledger, limits, _)
      |> types.within_clip_budget(limits)
    types.Request(..request, input:)
  }
  extension.Upstream(
    ..upstream,
    stream: fn(request, on_event) {
      upstream.stream(readable(request), on_event)
    },
    // counting would send each clip again, which is why requests with clips skip it.
    count: option.map(upstream.count, fn(count) {
      fn(request: types.Request) {
        let carried =
          list.map(request.input, types.readable_input(limits, _))
          |> list.flat_map(fn(input) {
            case input {
              types.UserImage(_, images) | types.ToolOutput(_, _, images) ->
                images
              _ -> []
            }
          })
        case
          list.any(carried, fn(image) {
            types.media_kind(image) != types.Picture
          })
        {
          True ->
            Error(types.Unsupported("a request with clips is not counted"))
          False -> count(readable(request))
        }
      }
    }),
  )
}

/// before the budget trim, which readable_requests applies on send.
pub fn clips_held(
  runtime: Runtime,
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> Int {
  media_copies.held(ledger(runtime), limits, inputs)
}

fn capacity(
  model: String,
  info: Option(extension.ModelInfo),
) -> Option(compaction.Capacity) {
  use tokens <- option.map(selection.window(model, info))
  case info {
    None -> compaction.Capacity(tokens, "compact-at")
    Some(info) -> catalog_capacity(info, tokens)
  }
}

fn catalog_capacity(
  info: extension.ModelInfo,
  tokens: Int,
) -> compaction.Capacity {
  let source = catalogued(info)
  let raised = selection.raised_window(info)
  let source = case raised == info.context_tokens {
    True -> source
    False -> source <> "; cap raised"
  }
  let source = case Some(tokens) == raised {
    True -> source
    False -> source <> "; compact-at"
  }
  compaction.Capacity(tokens, source)
}

/// Run the active strategy now, independent of its automatic threshold.
pub fn compact_history_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(types.Input),
) -> Result(List(types.Input), String) {
  prepare_view_scoped(
    runtime,
    prepared,
    model,
    source,
    None,
    instructions,
    summarize,
    history,
    True,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    None,
  )
  |> result.map(fn(prepared) { prepared.inputs })
}

/// Prepare one provider request and its strategy-neutral inspection facts.
/// `route` is the upstream `runtime.upstream` bound the request to: its
/// endpoint, catalog answer and image limits are what compaction weighs.
/// None is a caller with no route, whose model no catalog describes and
/// whose request takes any images.
pub fn prepare_view_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(types.Input),
  force: Bool,
  compacting: fn(compaction.ProgressUpdate) -> Nil,
  project: compaction.Project,
  replayable: fn() -> Bool,
  sizing: Option(compaction.Sizing),
) -> Result(compaction.Prepared, String) {
  view_scoped(
    runtime,
    prepared,
    model,
    source,
    route,
    instructions,
    summarize,
    history,
    force,
    compacting,
    project,
    replayable,
    sizing,
    None,
    compaction.prepare,
  )
}

/// The request the active strategy's saved state makes of `history`, the
/// way `prepare_view_scoped` would send it, except that it never compacts:
/// it writes nothing and calls no model. `sizing` is None for a caller with
/// no provider numbers, whose sizes are then all estimated. For a historical
/// request, `history_upper` also bounds reads of its canonical transcript.
pub fn project_view_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  history: List(types.Input),
  sizing: Option(compaction.Sizing),
  history_upper: Option(Int),
) -> Result(compaction.Prepared, String) {
  view_scoped(
    runtime,
    prepared,
    model,
    source,
    route,
    instructions,
    fn(_) { Error(compaction.Failed("a projection never summarizes")) },
    history,
    False,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    sizing,
    history_upper,
    compaction.project,
  )
}

fn canonical_prefix(
  ledger: store.Store,
  session: String,
  upper: Option(Int),
  users: Int,
) -> Result(List(types.Input), String) {
  let storage = extension.unscoped(ledger)
  use snapshot <- result.try(sdk_history.snapshot(storage, session))
  sdk_history.fold_sources(
    storage,
    snapshot,
    0,
    option.unwrap(upper, snapshot.upper),
    #(users, []),
    fn(acc, row) {
      let #(remaining, inputs) = acc
      let input = row.entry.input
      case compaction.is_user(input), remaining {
        True, 0 -> transcript.Stop(acc)
        True, _ -> transcript.Continue(#(remaining - 1, [input, ..inputs]))
        False, _ -> transcript.Continue(#(remaining, [input, ..inputs]))
      }
    },
  )
  |> result.map(fn(acc) { list.reverse(acc.1) })
}

fn view_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(types.Input),
  force: Bool,
  compacting: fn(compaction.ProgressUpdate) -> Nil,
  project: compaction.Project,
  replayable: fn() -> Bool,
  sizing: Option(compaction.Sizing),
  history_upper: Option(Int),
  view: fn(
    compaction.Strategy,
    List(compaction.Notes),
    compaction.Context,
    List(types.Input),
  ) -> Result(compaction.Prepared, String),
) -> Result(compaction.Prepared, String) {
  use _ <- result.try(owned_by(runtime, prepared.owner))
  let enabled = composition.extensions(prepared.composition)
  let #(endpoint, info, images) = case route {
    Some(upstream) -> #(
      extension.clean_endpoint(upstream.endpoint),
      upstream.model_info,
      upstream.images,
    )
    None -> #(None, None, types.any_images)
  }
  use window <- result.try(session_configuration.context_window(
    runtime.ledger,
    prepared.id,
  ))
  case extension.compaction(enabled) {
    None if force -> Error("no compaction strategy is enabled")
    None -> Ok(compaction.Prepared(history, None, False, 0))
    Some(strategy) -> {
      let strategy =
        compaction.with_prompt_policy(strategy, prepared.compaction_policy)
      let context =
        compaction.Context(
          prepared.id,
          model,
          source,
          capacity(model, info),
          window,
          force,
          summarize,
          compaction.compose_prior(
            list.filter(extension.folds(enabled), fn(folds) {
              !list.contains(folds.owners, strategy.name)
            }),
            runtime.ledger,
            prepared.id,
            project,
          ),
          images,
          compacting,
          project,
          replayable,
          None,
          extension.unscoped(runtime.ledger),
          option.lazy_unwrap(sizing, fn() {
            compaction.estimated_sizing(
              clip_cost.route(option.unwrap(endpoint, ""), model, images),
              instructions,
              tools(prepared),
            )
          }),
          Some(canonical_prefix(runtime.ledger, prepared.id, history_upper, _)),
        )
      let layers = case strategy.notes {
        True -> extension.notes(enabled)
        False -> []
      }
      // A strategy that raises fails the turn the way one returning an error
      // does, naming itself, rather than killing the turn's process.
      albedo_protect.guarded(fn() { view(strategy, layers, context, history) })
      |> result.map_error(fn(error) {
        "compaction " <> strategy.name <> ": " <> error
      })
    }
  }
}

pub fn inventory(host: Runtime) -> session_catalog.Inventory {
  session_catalog.Inventory(
    ledger(host),
    base(host),
    installed(host),
    quarantined(host),
    base_defaults(host),
    followers(host),
    peers(host),
  )
}

/// Loaded sessions whose composition is behind their desired one. They are
/// observed a few at a time: observation runs on the owner's worker slots, so
/// a wider window would only queue calls until their timeouts ran out.
pub fn needs_reload(
  host: Runtime,
  home: String,
) -> Result(List(String), String) {
  loaded_sessions(host)
  |> list.sized_chunk(runtime_state.boot_slots - 1)
  |> list.try_fold([], fn(ids, window) {
    use observed <- result.try(observe_window(host, home, window))
    Ok(list.append(observed, ids))
  })
}

/// The ids in `window` that need a reload, observed concurrently.
fn observe_window(
  host: Runtime,
  home: String,
  window: List(String),
) -> Result(List(String), String) {
  let answers = process.new_subject()
  let tickets =
    list.map(window, fn(id) {
      let answer = fn(outcome) { process.send(answers, #(id, outcome)) }
      let reserved =
        admission.submit_subject(
          host.admission,
          admission.Observation,
          id,
          runtime_state.ObserveComposition(home, id, _),
          runtime_state.observe_call_ms,
          answer,
          fn(reason) { answer(Error(session_catalog.Failed(reason))) },
        )
      case reserved {
        Ok(_) -> reserved
        Error(refusal) -> {
          answer(Error(session_catalog.Failed(refusal_reason(refusal))))
          reserved
        }
      }
    })
  let outcome =
    list.try_fold(window, [], fn(ids, _) {
      case process.receive(answers, runtime_state.observe_timeout_ms) {
        Error(Nil) -> Error("runtime composition observation is unavailable")
        Ok(#(_, Error(session_catalog.SessionMissing))) -> Ok(ids)
        Ok(#(_, Error(failure))) -> Error(session_catalog.failure_text(failure))
        Ok(#(id, Ok(observed))) ->
          Ok(case observed.needs_reload {
            True -> [id, ..ids]
            False -> ids
          })
      }
    })
  case outcome {
    Error(_) ->
      list.filter_map(tickets, fn(ticket) { ticket })
      |> list.each(admission.cancel)
    Ok(_) -> Nil
  }
  outcome
}

/// A last-known spare check, not a reservation. A racing open may drain the pool.
pub fn spare_available(runtime: Runtime) -> Bool {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.SpareAvailable,
    1000,
    fn(_) { False },
  )
}

/// Whether kernels should be released now (live ones are near the memory
/// budget), answered through `answer` without waiting for the runtime.
pub fn when_pressed(runtime: Runtime, answer: fn(Bool) -> Nil) -> Nil {
  let _submitted =
    submit(
      runtime,
      admission.Observation,
      "",
      fn(reply) { runtime_state.WhenPressed(reply) },
      answer,
      fn(_) { False },
    )
  Nil
}

/// A released session is waking: keep spares warm for the wakes that follow.
pub fn want_spares(runtime: Runtime) -> Nil {
  admission.notice(runtime.admission, fn() { runtime_state.WantSpares })
}

fn spare_target() -> Int {
  albedo_env.lookup("ALBEDO_KERNEL_SPARES")
  |> option.unwrap("")
  |> int.parse
  |> result.map(int.clamp(_, 0, 32))
  |> result.unwrap(2)
}

/// Published live-cell and job count. Unknown observations retain the kernel.
pub fn live_work(session: Session) -> Result(Int, Nil) {
  python.live_work(session.kernel)
}

/// Whether the kernel reports holding more than its memory cap.
pub fn bloated(session: Session) -> Bool {
  python.bloated(session.kernel)
}

/// Compact reservation counters, read through the bounded observation lane.
pub fn admission_snapshot(runtime: Runtime) -> String {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.AdmissionSnapshot,
    5000,
    fn(reason) {
      json.to_string(json.object([#("error", json.string(reason))]))
    },
  )
}
