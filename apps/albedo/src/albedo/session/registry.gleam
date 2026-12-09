//// The supervised session registry owns lifecycle, admission, schedules, and maintenance.

import albedo/generated/sql/session/registry_sql
import albedo/lifecycle/lifecycle
import albedo/storage/session_rows
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_bytes/ids
import albedo_sdk/accounts as account_pools
import albedo_sdk/family as families
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/oauth_flows
import albedo_sdk/prompts
import albedo_sdk/session_control as agents
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info
import albedo_sqlite

import albedo_clock
import albedo_process/actor_call
import albedo_sdk/startup
import albedo_sdk/storage

import albedo/accounts/quota
import albedo/acp/acp
import albedo/commands/terminals
import albedo/history/conversation
import albedo/history/history
import albedo/kernel as python
import albedo/kernel/link
import albedo/kernel/migrations/cell_images
import albedo/lifecycle/drain
import albedo/lifecycle/maintenance
import albedo/observation/bus
import albedo/refusal.{type Refusal}
import albedo/runtime
import albedo/session
import albedo/session/child_models
import albedo/session/family
import albedo/session/session/creation as session_creation
import albedo/session/session_control
import albedo/session/session_lookup
import albedo/session/session_preferences
import albedo/session/session_provider
import albedo/session/turn
import albedo/storage/mail
import albedo/storage/migrations
import albedo/storage/migrations/backup as snapshot
import albedo/storage/operations
import albedo/storage/state_expiry
import albedo/storage/transcript_text
import albedo/transfer/forwarding
import albedo/transfer/moves
import albedo/transfer/transfer as core_transfer
import albedo/transfer/transfers
import albedo/usage/usage
import albedo_env/log
import albedo_model as types
import albedo_process/registry as keyed
import albedo_protect
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/history as stored_history
import albedo_sdk/location
import albedo_sdk/migration
import albedo_sdk/oauth
import albedo_sdk/profiles as configuration
import albedo_sdk/store
import albedo_sdk/transfer
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

pub type Config {
  Config(
    home: String,
    token: String,
    idle_ms: Int,
    /// How long after its last turn an unwatched session stays loaded.
    unload_ms: Int,
    budget_kb: Int,
    state_expiry_seconds: Int,
    /// How old a tool output's images may get before the sweep elides them.
    image_retention_seconds: Int,
    /// How often schedules fire and letters left undelivered are retried.
    tick_ms: Int,
    /// The provider sign-in service the daemon starts. HTTP handlers
    /// reach sign-ins only through it.
    oauth: oauth_flows.Service,
  )
}

/// Minimum idle time before reclaiming detached session memory.
const detached_ms = 30_000

/// Examine idleness often enough to honour the limits, never more than once a minute.
fn sweep_interval(config: Config) -> Int {
  int.clamp(int.min(config.idle_ms, config.unload_ms) / 4, 250, 60_000)
}

pub type CreationSelection {
  CreationSelection(
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
    model: Option(child_models.Choice),
  )
}

pub type Message {
  /// A session under a client-chosen id. A child carries the provider and
  /// model its creator resolved (see `child_models`), so the registry never
  /// lists models itself.
  CreateIdentified(
    String,
    session_creation.Intent,
    Result(CreationSelection, Refusal),
    Subject(Result(Creating, Refusal)),
  )
  /// The caller committed this creation; hold the session it made.
  Created(String, session_creation.Intent, Subject(Result(Nil, Refusal)))

  /// A session in a workspace, on a named provider or the active one, with a
  /// model or "" for the provider's.
  Create(
    String,
    Option(String),
    String,
    Subject(Result(conversation.Info, String)),
  )
  Lookup(String, Subject(Result(session.Session, Refusal)))
  /// A session created in the store by some other path, such as the archive a
  /// rewind keeps: hold it like any other, so a lookup finds it.
  Adopt(String)
  /// Start an idle session that waits on work, so it can warm again.
  Rewarm(String)
  Existing(String, Subject(Result(Option(session.Session), Refusal)))
  /// Saved profiles were renamed, old name first; sessions on them follow.
  ChatNameChanged
  RenameProfiles(List(#(String, String)))
  SessionDeleted(String)
  /// What an agent asks of other sessions, through the agents seam. A spawn or
  /// start carries the provider and model its caller resolved.
  AgentOp(
    agents.Op,
    Option(child_models.Choice),
    Subject(Result(AgentPlan, String)),
  )
  /// An agent's creator committed it; hold and start the new session.
  HoldAgent(
    conversation.Info,
    Option(identity.Member),
    Subject(Result(Nil, Refusal)),
  )
  Host(Subject(Result(runtime.Runtime, Refusal)))
  WorkerDown(process.Down)
  Sweep
  ScheduleTick
  /// A stored letter may be deliverable now: it was posted while its recipient
  /// was not running, or a recipient that refused it while busy has come to
  /// rest.
  MailWaiting
  /// With `stop_kernels`, closing sessions ends their kernels instead of
  /// leaving them for the next daemon. The VM halts by `deadline_ms` whether
  /// or not the drain finished.
  Shutdown(stop_kernels: Bool, deadline_ms: Int)
  ReadHealth(Subject(Result(Nil, String)))
}

type State {
  State(
    host: runtime.Runtime,
    config: Config,
    sessions: Dict(String, #(conversation.Info, Option(session.Session))),
    self: Subject(Message),
    scheduling: Option(process.Pid),
    maintenance: Option(process.Pid),
    /// Mail arrived while a dispatcher ran; read the inbox again after it.
    mail_waiting: Bool,
    stage: Stage,
    last_state_expiry: Int,
  )
}

/// Whether the registry serves from the store. Once it does not, every
/// request is refused in its handler's error shape rather than reaching a
/// store that is closing or gone.
type Stage {
  Open
  /// Shutdown is closing sessions and then the store; the VM halts after.
  Closing
  /// The store died while the VM lives on.
  Orphaned
}

/// Why a registry that is not open refuses.
const closed = "daemon is shutting down"

fn handle(state: State, message: Message) -> actor.Next(State, a) {
  case state.stage, message {
    Open, _ -> serve(state, message)
    // A second shutdown while the first drains must not cut it short.
    Closing, Shutdown(..) -> actor.continue(state)
    Orphaned, Shutdown(..) -> {
      lifecycle.shutdown()
      actor.continue(state)
    }
    _, _ -> {
      refuse(state, message)
      actor.continue(state)
    }
  }
}

fn serve(state: State, message: Message) -> actor.Next(State, a) {
  case message {
    CreateIdentified(id, creation, choice, reply) -> {
      process.send(reply, Ok(create_identified(state, id, creation, choice)))
      actor.continue(state)
    }
    Created(id, intent, reply) -> {
      let state = created(state, id, intent)
      process.send(reply, Ok(Nil))
      actor.continue(state)
    }
    ReadHealth(reply) -> {
      process.send(reply, Ok(Nil))
      actor.continue(state)
    }
    Create(cwd, provider, model, reply) ->
      handle_create(state, cwd, provider, model, reply)
    AgentOp(op, choice, reply) -> {
      let #(state, answer) = agent_op(state, op, choice)
      process.send(reply, answer)
      actor.continue(state)
    }
    HoldAgent(info, member, reply) ->
      handle_hold_agent(state, info, member, reply)
    Lookup(id, reply) -> {
      let #(state, found) = activate(state, id)
      process.send(reply, found)
      actor.continue(state)
    }
    Adopt(id) -> handle_adopt(state, id)
    Rewarm(id) -> handle_rewarm(state, id)
    Existing(id, reply) -> handle_existing(state, id, reply)
    Host(reply) -> {
      process.send(reply, Ok(state.host))
      actor.continue(state)
    }
    WorkerDown(process.ProcessDown(_, pid, _)) ->
      handle_process_down(state, pid)
    WorkerDown(_) -> actor.continue(state)
    ChatNameChanged -> handle_chat_name_changed(state)
    RenameProfiles(renames) -> handle_rename_profiles(state, renames)
    SessionDeleted(id) ->
      actor.continue(State(..state, sessions: dict.delete(state.sessions, id)))
    ScheduleTick -> handle_schedule_tick(state)
    MailWaiting -> handle_mail_waiting(state)
    Sweep -> handle_sweep(state)
    Shutdown(stop_kernels, deadline_ms) ->
      handle_shutdown(state, stop_kernels, deadline_ms)
  }
}

fn handle_process_down(state: State, pid: process.Pid) -> actor.Next(State, a) {
  case state.scheduling == Some(pid), state.maintenance == Some(pid) {
    True, _ -> {
      let state = State(..state, scheduling: None)
      case state.mail_waiting {
        True -> actor.continue(dispatch(state, False))
        False -> actor.continue(state)
      }
    }
    _, True -> actor.continue(State(..state, maintenance: None))
    False, False -> actor.continue(handle_worker_down(state, pid))
  }
}

fn handle_create(
  state: State,
  cwd: String,
  provider: Option(String),
  model: String,
  reply: Subject(Result(conversation.Info, String)),
) -> actor.Next(State, a) {
  let created = {
    use workspace <- result.try(
      locations.workspace(cwd)
      |> result.map_error(fn(failure) { failure.detail }),
    )
    use provider <- result.try(
      case provider {
        Some(name) -> configuration.named(state.config.home, name)
        None -> configuration.active(state.config.home)
      }
      |> result.map_error(configuration.explain),
    )
    let model = case model {
      "" -> provider.model
      _ -> model
    }
    use effort <- result.try(
      selected_effort(state, provider.name, model, None)
      |> result.map_error(refusal.explain),
    )
    let info =
      session_info.Info(
        ids.random_hex(16),
        "new session",
        location.to_string(workspace),
        provider.name,
        model,
        provider.protocol,
        session_info.Idle,
        None,
        effort,
        False,
        None,
        None,
        None,
      )
    case
      string.trim(info.model) != ""
      && string.code_unit_size(info.model) <= 512
      && !string.contains(info.model, "\r")
      && !string.contains(info.model, "\n")
    {
      False -> Error("expected a model")
      True ->
        conversation.create(runtime.ledger(state.host), info)
        |> result.replace(info)
    }
  }
  process.send(reply, created)
  case created {
    Ok(info) -> actor.continue(holding(state, info.id, #(info, None)))
    Error(_) -> actor.continue(state)
  }
}

fn handle_hold_agent(
  state: State,
  info: conversation.Info,
  member: Option(identity.Member),
  reply: Subject(Result(Nil, Refusal)),
) -> actor.Next(State, a) {
  let _announced = option.map(member, bus.spawned)
  let state = holding(state, info.id, #(info, None))
  let #(state, _) = activate(state, info.id)
  process.send(reply, Ok(Nil))
  actor.continue(state)
}

fn handle_adopt(state: State, id: String) -> actor.Next(State, a) {
  case stored_history.get(storage.host(runtime.ledger(state.host)), id) {
    Ok(info) -> actor.continue(holding(state, id, #(info, None)))
    Error(_) -> actor.continue(state)
  }
}

fn handle_rewarm(state: State, id: String) -> actor.Next(State, a) {
  let #(state, found) = activate(state, id)
  case found {
    Ok(worker) -> session.rewarm(worker)
    Error(_) -> Nil
  }
  // Its parent waits on the same work: the report it ends in.
  case families.get(storage.host(runtime.ledger(state.host)), id) {
    Ok(Some(member)) if !member.closed ->
      process.send(state.self, Rewarm(member.parent))
    _ -> Nil
  }
  actor.continue(state)
}

fn handle_existing(
  state: State,
  id: String,
  reply: Subject(Result(Option(session.Session), Refusal)),
) -> actor.Next(State, a) {
  process.send(
    reply,
    Ok(case dict.get(state.sessions, id) {
      Ok(#(_, Some(worker))) ->
        case session.alive(worker) {
          True -> Some(worker)
          False -> None
        }
      _ -> None
    }),
  )
  actor.continue(state)
}

fn handle_chat_name_changed(state: State) -> actor.Next(State, a) {
  dict.each(state.sessions, fn(_, entry) {
    case entry.1 {
      Some(worker) -> session.chat_name_changed(worker)
      None -> Nil
    }
  })
  actor.continue(state)
}

fn handle_rename_profiles(
  state: State,
  renames: List(#(String, String)),
) -> actor.Next(State, a) {
  let sessions =
    dict.map_values(state.sessions, fn(_, entry) {
      let #(info, worker) = entry
      case worker {
        Some(worker) -> session.rename_profiles(worker, renames)
        None -> Nil
      }
      // A deleted profile's sessions keep naming it, as the store does.
      let provider = case list.key_find(renames, info.provider) {
        Ok(to) if to != conversation.retired -> to
        _ -> info.provider
      }
      #(session_info.Info(..info, provider: provider), worker)
    })
  actor.continue(State(..state, sessions: sessions))
}

fn handle_schedule_tick(state: State) -> actor.Next(State, a) {
  let _timer =
    albedo_clock.send_after(state.self, state.config.tick_ms, ScheduleTick)
  case state.scheduling {
    Some(_) -> actor.continue(state)
    None -> actor.continue(dispatch(state, True))
  }
}

fn handle_mail_waiting(state: State) -> actor.Next(State, a) {
  case state.scheduling {
    Some(_) -> actor.continue(State(..state, mail_waiting: True))
    None -> actor.continue(dispatch(state, False))
  }
}

fn handle_sweep(state: State) -> actor.Next(State, a) {
  let state = start_sweep(state)
  let _timer =
    albedo_clock.send_after(state.self, sweep_interval(state.config), Sweep)
  actor.continue(state)
}

fn handle_shutdown(
  state: State,
  stop_kernels: Bool,
  deadline_ms: Int,
) -> actor.Next(State, a) {
  // Off the registry, which stays up refusing until the VM halts, so a
  // caller queued behind the drain gets an answer, not a dead callee.
  start_shutdown(state, stop_kernels, deadline_ms)
  actor.continue(State(..state, stage: Closing))
}

fn handle_worker_down(state: State, pid: process.Pid) -> State {
  let entry =
    dict.values(state.sessions)
    |> list.find(fn(pair) {
      case pair.1 {
        Some(worker) -> process.subject_owner(worker) == Ok(pid)
        None -> False
      }
    })
  case entry {
    Error(_) -> state
    Ok(#(previous, _)) -> handle_session_worker_down(state, pid, previous)
  }
}

fn handle_session_worker_down(
  state: State,
  pid: process.Pid,
  previous: conversation.Info,
) -> State {
  // It cannot announce that it stopped; remove its own mark.
  bus.forget_running(previous.id, pid)
  case
    store.query(runtime.ledger(state.host), fn(db) {
      store.transaction(db, fn() {
        operations.interrupt_compactions_in(db, previous.id)
      })
    })
  {
    Ok(_) -> Nil
    Error(reason) -> log.warning("compaction owner cleanup: " <> reason)
  }
  case
    session_lookup.info(storage.host(runtime.ledger(state.host)), previous.id)
  {
    Ok(info) -> holding(state, info.id, #(info, None))
    Error(refusal.SessionNotFound) ->
      State(..state, sessions: dict.delete(state.sessions, previous.id))
    Error(reason) -> {
      log.warning(
        "session observation after owner stop: " <> refusal.explain(reason),
      )
      holding(state, previous.id, #(previous, None))
    }
  }
}

fn start_sweep(state: State) -> State {
  case state.maintenance {
    Some(_) -> state
    None -> {
      let config = state.config
      let now = usage.now() / 1000
      let should_expire =
        now - state.last_state_expiry
        >= state_expiry.sweep_seconds(int.min(
          config.state_expiry_seconds,
          config.image_retention_seconds,
        ))
      let registry = state.self
      let sweep =
        maintenance.Sweep(
          home: config.home,
          on_deleted: fn(id) { process.send(registry, SessionDeleted(id)) },
          ledger: runtime.ledger(state.host),
          host: state.host,
          workers: dict.values(state.sessions)
            |> list.filter_map(fn(entry) {
              option.map(entry.1, fn(worker) { #(entry.0.id, worker) })
              |> option.to_result(Nil)
            }),
          idle_ms: config.idle_ms,
          unload_ms: config.unload_ms,
          budget_kb: config.budget_kb,
          detached_ms: detached_ms,
          state_expiry_seconds: config.state_expiry_seconds,
          image_retention_seconds: config.image_retention_seconds,
          expire_states: should_expire,
          now_seconds: now,
        )
      let worker = process.spawn_unlinked(fn() { maintenance.run(sweep) })
      let _monitor = process.monitor(worker)
      State(
        ..state,
        maintenance: Some(worker),
        last_state_expiry: case should_expire {
          True -> now
          False -> state.last_state_expiry
        },
      )
    }
  }
}

fn start_shutdown(state: State, stop_kernels: Bool, deadline_ms: Int) -> Nil {
  let workers = workers(state)
  let host = state.host
  withdraw_host(process.self())
  let _drainer =
    process.spawn_unlinked(fn() {
      drain.within(deadline_ms, halt, fn(step, ends) {
        case stop_kernels {
          True -> Nil
          False ->
            step("detaching kernels", fn() { runtime.detach_kernels(host) })
        }
        let closing_label = case list.length(workers) {
          1 -> "closing 1 session"
          count -> "closing " <> int.to_string(count) <> " sessions"
        }
        step(closing_label, fn() { close_workers(workers) })
        step("stopping terminals", fn() { terminals.stop_all() })
        step("stopping the runtime", fn() { stop_runtime(host, ends) })
      })
    })
  Nil
}

/// A registry that is not open answers without the store, which may be gone.
fn refuse(state: State, message: Message) -> Nil {
  case message {
    CreateIdentified(_, _, _, reply) ->
      process.send(reply, Error(refusal.DaemonShuttingDown))
    Created(_, _, reply) ->
      process.send(reply, Error(refusal.DaemonShuttingDown))
    ReadHealth(reply) -> process.send(reply, Error(closed_health(state.stage)))
    Create(_, _, _, reply) -> process.send(reply, Error(closed))
    Lookup(_, reply) -> process.send(reply, Error(refusal.DaemonShuttingDown))
    Adopt(_) | Rewarm(_) | RenameProfiles(_) | ChatNameChanged -> Nil
    Existing(_, reply) -> process.send(reply, Error(refusal.DaemonShuttingDown))
    AgentOp(_, _, reply) -> process.send(reply, Error(closed))
    HoldAgent(_, _, reply) ->
      process.send(reply, Error(refusal.DaemonShuttingDown))
    Host(reply) -> process.send(reply, Error(refusal.DaemonShuttingDown))
    WorkerDown(_)
    | SessionDeleted(_)
    | Sweep
    | ScheduleTick
    | MailWaiting
    | Shutdown(..) -> Nil
  }
}

fn closed_health(stage: Stage) -> String {
  case stage {
    Closing -> "daemon_stopping"
    _ -> "daemon_unavailable"
  }
}

/// The drain's last step: stops `host` by a margin before `ends`, the
/// drain's deadline, so the runtime's own waits end and it answers before
/// the drain gives up on the step.
@internal
pub fn stop_runtime(host: runtime.Runtime, ends: Int) -> Nil {
  runtime.stop_by(host, ends - drain.step_margin_ms)
}

fn close_workers(workers: List(session.Session)) -> Nil {
  let done = process.new_subject()
  list.each(workers, fn(worker) {
    let _closer =
      process.spawn_unlinked(fn() {
        let _closed = albedo_protect.guarded(fn() { Ok(session.close(worker)) })
        process.send(done, Nil)
      })
    Nil
  })
  list.each(workers, fn(_) {
    let _waited = process.receive(done, 30_000)
    Nil
  })
}

fn workers(state: State) -> List(session.Session) {
  dict.values(state.sessions)
  |> list.filter_map(fn(pair) { option.to_result(pair.1, Nil) })
}

/// Whether this build may open a home's storage.
pub type StorageCheck {
  Ready
  /// A newer build ran these breaking migrations; this one would misread
  /// what they wrote.
  Refused(names: List(String))
}

/// How many pre-upgrade copies `check_storage` keeps in `backups/`.
const kept_backups = 3

/// Checks `home`'s breaking-migration record before anything opens its
/// storage. A recorded name this build does not know refuses the home,
/// unwritten. Otherwise, when the home already has a record and this
/// startup is about to run a breaking migration it lacks, the database is
/// first copied whole to `backups/albedo-before-breaking-<ms>.sqlite`, the
/// newest `kept_backups` such copies are kept, and the pending names are
/// recorded with the copy. A home with no record yet is a new home, or one
/// from before the record that this startup backfills; it is not copied.
pub fn check_storage(
  home: String,
  installed: List(extension.Extension),
) -> Result(StorageCheck, String) {
  let database = home <> "/albedo.sqlite"
  use recorded <- result.try(migration.recorded(database))
  let known = known_migrations(installed, migrations.retired)
  case list.filter(recorded, fn(name) { !list.contains(known, name) }) {
    [_, ..] as unknown -> Ok(Refused(unknown))
    [] -> {
      let pending =
        list.flatten([
          migrations.breaking(),
          [cell_images.name],
          extension.breaking_migration_names(installed),
        ])
        |> list.filter(fn(name) { !list.contains(recorded, name) })
      case recorded, pending {
        [], _ | _, [] -> Ok(Ready)
        _, _ -> {
          let directory = home <> "/backups"
          let backup =
            directory
            <> "/albedo-before-breaking-"
            <> int.to_string(usage.now())
            <> ".sqlite"
          io.println(
            "storage: copying the home to "
            <> backup
            <> " before breaking migrations "
            <> string.join(pending, ", "),
          )
          use _ <- result.try(migration.back_up(database, pending, backup))
          snapshot.keep_newest(
            directory,
            "albedo-before-breaking-",
            kept_backups,
          )
          Ok(Ready)
        }
      }
    }
  }
}

/// Every migration this build knows: those it declares, core, kernel, and
/// `installed` extensions', whether breaking or not, and the `retired` ones
/// it no longer declares.
pub fn known_migrations(
  installed: List(extension.Extension),
  retired: List(String),
) -> List(String) {
  list.flatten([
    migrations.names(),
    [cell_images.name],
    extension.migration_names(installed),
    retired,
  ])
}

/// Creates core's tables on `ledger`, as startup does before its data
/// migrations. In-process tests build a daemon's schema through it.
pub fn initialise_core(ledger: store.Store) -> Result(Nil, String) {
  use _ <- result.try(
    startup.measure("conversation schema", fn() {
      conversation.initialise(ledger)
    }),
  )
  use _ <- result.try(quota.initialise(ledger))
  use _ <- result.try(family.initialise(ledger))
  use _ <- result.try(worktree.initialise(storage.host(ledger)))
  use _ <- result.try(transfers.initialise(ledger))
  moves.initialise(ledger)
}

/// Schema and one-time migrations, before any session starts.
pub fn prepare_storage(
  config: Config,
  host: runtime.Runtime,
) -> Result(Nil, String) {
  let ledger = runtime.ledger(host)
  use existing <- result.try(
    store.reading(ledger, fn(db) {
      registry_sql.session_schema_exists(db: db)
      |> albedo_sqlite.first(missing: "schema unavailable")
    }),
  )
  let initialise = fn() { initialise_core(ledger) }
  // Existing transcript recovery keeps its bounded commits and resumes after interruption.
  use _ <- result.try(case existing {
    0 -> store.initialise(ledger, initialise)
    _ -> initialise()
  })
  use _ <- result.try(transfers.expire(ledger, config.home))
  use upgraded <- result.try(migrate_session_data(host, config))
  // Before anything reattaches: kernels another daemon booted stay its own.
  use disowned <- result.try(link.disown(runtime.ledger(host)))
  use _ <- result.try(
    startup.measure("recover staged", fn() {
      python.recover_staged(runtime.ledger(host))
    }),
  )
  report_storage_recovery(upgraded, disowned)
  case
    startup.measure("credentials migration", fn() {
      credentials.migrate(config.home, int.to_string(usage.now()))
    })
  {
    Ok([]) -> Nil
    Ok(moved) ->
      io.println(
        "credentials: moved secrets from "
        <> string.join(moved, ", ")
        <> " into creds.json",
      )
    Error(reason) -> io.println("credentials: not migrated: " <> reason)
  }
  use _ <- result.try(case configuration.legacy(config.home) {
    Ok(provider) ->
      conversation.assign_provider(runtime.ledger(host), provider.name)
    Error(_) -> Ok(Nil)
  })
  use _ <- result.try(
    startup.measure("preference migration", fn() {
      session_preferences.migrate(config.home, runtime.inventory(host))
    }),
  )
  Ok(Nil)
}

fn report_storage_recovery(
  upgraded: List(#(String, Int)),
  disowned: Int,
) -> Nil {
  list.each(upgraded, fn(migration) {
    case migration.1 {
      0 -> Nil
      rows ->
        io.println(
          "migration " <> migration.0 <> ": " <> int.to_string(rows) <> " rows",
        )
    }
  })
  case disowned {
    0 -> Nil
    rows ->
      io.println(
        "kernel records: left "
        <> int.to_string(rows)
        <> " kernels of another daemon's home alone",
      )
  }
}

fn migrate_session_data(
  host: runtime.Runtime,
  config: Config,
) -> Result(List(#(String, Int)), String) {
  let backup =
    config.home
    <> "/backups/albedo-before-image-store-"
    <> int.to_string(usage.now())
    <> ".sqlite"
  use core <- result.try(
    startup.measure("core data migrations", fn() {
      migrations.run(runtime.ledger(host), backup)
    }),
  )
  use _ <- result.try(
    store.query(runtime.ledger(host), fn(db) {
      store.transaction(db, fn() { operations.cancel_acp_pending_in(db) })
    }),
  )
  // The kernel's own data upgrade keeps the name the migrations table records.
  // Cell outputs keep references to images moved out of them.
  use cells <- result.try(
    startup.measure("kernel data migrations", fn() {
      migration.apply(
        runtime.ledger(host),
        cell_images.name,
        migration.Breaking,
        fn() { cell_images.run(runtime.ledger(host), backup) },
      )
    }),
  )
  use upgraded <- result.try(
    startup.measure("extension data migrations", fn() {
      runtime.migrate(host, config.home, backup)
    }),
  )
  Ok(list.flatten([core, [#(cell_images.name, cells)], upgraded]))
}

/// The session registry. It restarts on a crash: sessions keep running, since
/// they are not linked to it, and the new registry adopts the live ones.
pub fn start(
  config: Config,
  host: runtime.Runtime,
  name: process.Name(Message),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(30_000, fn(self) {
    // A store that died while the VM lives on leaves nothing to serve: come
    // up empty and refusing, with none of the store-backed timers below.
    let ledger = runtime.ledger(host)
    let stage = case process.is_alive(store.owner(ledger)) {
      True -> Open
      False -> Orphaned
    }
    case stage {
      Open -> publish_host(process.self(), host)
      _ -> Nil
    }
    use saved <- result.try(case stage {
      Open -> conversation.list(ledger)
      _ -> Ok([])
    })
    use waiting <- result.try(mail.recipients(ledger))
    let sessions =
      list.map(saved, restore_session(host, config.home, waiting, _))
    let _reclaimed =
      maintenance.reclaim(
        config.home,
        albedo_clock.system_seconds(),
        [],
        [],
        list.map(saved, fn(info) { info.id }),
      )
    case stage {
      Open -> open_registry(self, host, ledger, config, saved)
      _ -> Nil
    }
    Ok(
      actor.initialised(State(
        host,
        config,
        dict.from_list(sessions),
        self,
        None,
        None,
        False,
        stage,
        0,
      ))
      |> actor.returning(self)
      |> actor.selecting(
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(WorkerDown),
      ),
    )
  })
  |> actor.named(name)
  |> actor.on_message(handle)
  |> actor.start
}

fn restore_session(
  host: runtime.Runtime,
  home: String,
  waiting: List(String),
  info: conversation.Info,
) -> #(String, #(conversation.Info, Option(session.Session))) {
  let worker = case
    session.live(info.id),
    conversation.resumable(info.stage) || list.contains(waiting, info.id)
  {
    // Still running from before a registry restart: adopt it.
    Some(worker), _ -> {
      watch(worker)
      Some(worker)
    }
    None, True ->
      case session.start(host, info, home) {
        Ok(worker) -> {
          watch(worker)
          Some(worker)
        }
        Error(error) -> {
          report_start_error(info.id, error)
          io.println(
            "session unavailable: "
            <> info.id
            <> "; recovery will retry when opened",
          )
          None
        }
      }
    None, False -> None
  }
  #(info.id, #(info, worker))
}

fn open_registry(
  self: Subject(Message),
  host: runtime.Runtime,
  ledger: store.Store,
  config: Config,
  saved: List(conversation.Info),
) -> Nil {
  let _sweep_timer =
    albedo_clock.send_after(self, sweep_interval(config), Sweep)
  let _tick_timer = albedo_clock.send_after(self, config.tick_ms, ScheduleTick)
  // The backlog of a home from before the text index.
  let _drainer =
    process.spawn_unlinked(fn() { transcript_text.drain(ledger, fn() { True }) })
  // Letters left from before a restart go out now, not a tick later.
  process.send(self, MailWaiting)
  // A parent idle on children the restart resumes waits on them.
  list.each(waiting_parents(ledger, saved), fn(parent) {
    process.send(self, Rewarm(parent))
  })
  // Agents start and stop other sessions from kernel host routes.
  // Model choices are resolved here, in the caller's process: listing a
  // provider's models can wait on its endpoint.
  session_control.register(handle_session_control(
    self,
    host,
    ledger,
    config.home,
    _,
  ))
  mail.on_waiting(fn() { process.send(self, MailWaiting) })
}

fn handle_session_control(
  self: Subject(Message),
  host: runtime.Runtime,
  ledger: store.Store,
  home: String,
  op: agents.Op,
) -> Result(agents.Reply, String) {
  let resolve = fn(id, model) {
    session_lookup.info(storage.host(ledger), id)
    |> result.try(child_models.resolve(host, home, _, model))
  }
  case op {
    agents.Models(id, intent) ->
      available_agent_models(host, ledger, home, id, intent)
    agents.Switch(caller, id, model) -> {
      use info <- result.try(stored_history.get(storage.host(ledger), id))
      use #(provider, model) <- result.try(
        child_models.resolve_switch(host, home, info, model)
        |> result.map_error(refusal.explain),
      )
      use worker <- result.try(
        lookup(self, id) |> result.map_error(refusal.explain),
      )
      session.switch_model(worker, caller, provider.name, model)
      |> result.map(fn(pending) {
        agents.Switched(provider.name <> "/" <> model, pending)
      })
    }
    agents.RestartKernel(id, by) -> {
      use worker <- result.try(
        lookup(self, id) |> result.map_error(refusal.explain),
      )
      session.restart_kernel(worker, by)
      |> result.map(fn(report) {
        agents.RestartedKernel(session.kernel_restart_json(report))
      })
    }
    agents.Spawn(parent, _, _, model, _, _, _, intent, _, _) -> {
      let checked =
        verify_spawn_cyber_access(
          host,
          home,
          parent,
          resolve(parent, model),
          intent,
        )
      dispatch_agent_op(self, op, Some(checked))
    }
    agents.Start(caller, _, _, model, _, _, _, _, _) ->
      dispatch_agent_op(self, op, Some(resolve(caller, model)))
    _ -> dispatch_agent_op(self, op, None)
  }
}

fn available_agent_models(
  host: runtime.Runtime,
  ledger: store.Store,
  home: String,
  id: String,
  intent: Option(String),
) -> Result(agents.Reply, String) {
  use info <- result.try(stored_history.get(storage.host(ledger), id))
  let choices = child_models.available(host, home, info)
  case intent {
    None -> Ok(agents.AvailableModels(choices))
    Some("daybreak_blue") ->
      list.try_fold(choices, [], fn(found, choice) {
        filter_daybreak_model(host, home, info, found, choice)
      })
      |> result.map(fn(found) { agents.AvailableModels(list.reverse(found)) })
    Some(_) -> Error("unsupported cyber_access")
  }
}

fn filter_daybreak_model(
  host: runtime.Runtime,
  home: String,
  info: conversation.Info,
  found: List(String),
  choice: String,
) -> Result(List(String), String) {
  use #(provider, model) <- result.try(
    child_models.resolve(host, home, info, choice)
    |> result.map_error(refusal.explain),
  )
  case provider.extension {
    "codex" ->
      case
        runtime.cyber_access(
          host,
          info.id,
          home,
          provider.name,
          provider.extension,
          model,
          provider.protocol,
        )
      {
        Ok(True) -> Ok([choice, ..found])
        Ok(False) -> Ok(found)
        Error(reason) ->
          Error("cannot verify Daybreak Blue for " <> choice <> ": " <> reason)
      }
    _ -> Ok(found)
  }
}

fn verify_spawn_cyber_access(
  host: runtime.Runtime,
  home: String,
  parent: String,
  choice: child_models.Choice,
  intent: Option(String),
) -> child_models.Choice {
  case choice, intent {
    Ok(#(provider, selected)), Some("daybreak_blue") ->
      case
        runtime.cyber_access(
          host,
          parent,
          home,
          provider.name,
          provider.extension,
          selected,
          provider.protocol,
        )
      {
        Ok(True) -> choice
        Ok(False) ->
          Error(refusal.Unavailable(
            "Daybreak Blue unavailable for selected account/model",
          ))
        Error(reason) ->
          Error(refusal.Unavailable("cannot verify Daybreak Blue: " <> reason))
      }
    _, None -> choice
    _, Some(_) -> Error(refusal.Unavailable("unsupported cyber_access"))
  }
}

fn dispatch_agent_op(
  self: Subject(Message),
  op: agents.Op,
  choice: Option(child_models.Choice),
) -> Result(agents.Reply, String) {
  actor_call.try_call(self, 60_000, AgentOp(op, choice, _))
  |> result.replace_error("session registry is unavailable")
  |> result.flatten
  |> result.try(run_agent_plan(self, _))
}

/// One dispatcher at a time, off the registry: due schedules on a tick, then
/// the inbox.
fn dispatch(state: State, schedules: Bool) -> State {
  let host = state.host
  let db = runtime.ledger(host)
  let registry = state.self
  let worker =
    process.spawn_unlinked(fn() {
      case schedules {
        True -> {
          let _pruned_ops = operations.prune(db)
          let _pruned_creation = conversation.prune_creation(db)
          forwarding.sweep(db)
          moves.collect_all(db)
          dispatch_schedules(host, registry)
        }
        False -> Nil
      }
      dispatch_mail(host, registry)
    })
  let _monitor = process.monitor(worker)
  State(..state, scheduling: Some(worker), mail_waiting: False)
}

fn dispatch_schedules(
  host: runtime.Runtime,
  registry: Subject(Message),
) -> Nil {
  let time = albedo_clock.system_seconds()
  list.each(runtime.schedules(host), fn(due) {
    case due(runtime.ledger(host), time) {
      Error(error) -> log.warning("scheduler query failed: " <> error)
      Ok(jobs) -> list.each(jobs, dispatch_schedule(host, registry, _))
    }
  })
}

/// Make sure each session with a waiting row that starts a turn reads it: a
/// session not running is loaded and reads its inbox as it starts, and a
/// running one is reminded, which covers a hand-off that did not land. The
/// rows of a session that moved away are settled here instead.
fn dispatch_mail(host: runtime.Runtime, registry: Subject(Message)) -> Nil {
  let db = runtime.ledger(host)
  case mail.recipients(db) {
    Error(error) -> log.warning("mail inbox query failed: " <> error)
    Ok(recipients) -> list.each(recipients, dispatch_to(host, registry, _))
  }
}

fn dispatch_to(
  host: runtime.Runtime,
  registry: Subject(Message),
  recipient: String,
) -> Nil {
  let db = runtime.ledger(host)
  let outcome = case moves.moved(db, recipient) {
    Error(error) -> Error(refusal.Unavailable(error))
    Ok(Some(record)) ->
      settle_moved(host, recipient, moves.refusal(record).detail)
      |> refusal.storage
    Ok(None) ->
      lookup(registry, recipient) |> result.map(fn(_) { mail.tell(recipient) })
  }
  case outcome {
    Ok(_) -> Nil
    // Refused by a closing registry: it goes out after the restart.
    Error(refusal.DaemonShuttingDown) -> Nil
    Error(reason) ->
      log.warning(
        "inbox of " <> recipient <> " not read: " <> refusal.explain(reason),
      )
  }
}

/// A moved session runs nothing here, so the rows that would start a turn are
/// settled: a letter's sender is written back to, or its hook or bot disarmed
/// by its owner, and anything else is dropped with the reason. The rows that
/// never start a turn are the session's to write into its transcript.
fn settle_moved(
  host: runtime.Runtime,
  recipient: String,
  detail: String,
) -> Result(Nil, String) {
  let db = runtime.ledger(host)
  use waiting <- result.try(mail.queued(db, recipient))
  list.try_each(waiting, fn(row) {
    case row.delivery, mail.is_letter(row.letter.kind) {
      mail_value.NextTurn, _ | mail_value.Attach, _ -> Ok(Nil)
      _, True -> {
        moves.refuse_letter(
          db,
          core_transfer.adapters(host),
          row.letter,
          detail,
        )
        Ok(Nil)
      }
      _, False -> {
        record(db, row.letter.id, detail)
        store.query(db, mail.drop_in(_, recipient, [row.letter.id]))
        |> result.replace(Nil)
      }
    }
  })
}

fn record(db: store.Store, id: String, reason: String) -> Nil {
  case mail.record_failure(db, id, reason) {
    Ok(_) -> Nil
    Error(error) -> log.warning("mail failure could not be saved: " <> error)
  }
}

fn dispatch_schedule(
  host: runtime.Runtime,
  registry: Subject(Message),
  job: extension.Due,
) -> Nil {
  let db = runtime.ledger(host)
  let id = int.to_string(job.id)
  let skipped = job.kind == "heartbeat" && bus.is_running(job.session)
  case
    transfers.occurred(
      db,
      transfer.kind_name(transfer.schedule),
      id,
      int.to_string(job.next_at),
    ),
    lookup(registry, job.session)
  {
    // The daemon this session moved from ran it after its export.
    True, _ -> advance(db, job)
    False, Error(_) -> Nil
    // A heartbeat skips a busy session.
    False, Ok(_) if skipped -> advance(db, job)
    False, Ok(_) ->
      case moves.moved(db, job.session) {
        Ok(Some(_)) ->
          moves.refuse(
            db,
            core_transfer.adapters(host),
            transfer.Arrival(transfer.schedule, id, job.session),
          )
        Ok(None) ->
          case store_occurrence(db, job, id) {
            Ok(True) -> moves.ran_schedule(db, job.session, job.id, job.next_at)
            Ok(False) -> Nil
            // A full inbox or a failed write: the next tick tries again.
            Error(error) ->
              log.warning("schedule occurrence not queued: " <> error)
          }
        Error(error) -> log.warning("schedule move check failed: " <> error)
      }
  }
}

/// The occurrence's prompt, posted in the transaction that advances it, so
/// it is queued exactly once; False when another tick already advanced it. It
/// steers a running turn like a typed message.
fn store_occurrence(
  db: store.Store,
  job: extension.Due,
  id: String,
) -> Result(Bool, String) {
  let display = "[scheduled " <> job.kind <> " #" <> id <> "] " <> job.prompt
  let text =
    "[scheduled "
    <> job.kind
    <> " #"
    <> id
    <> " — final text stays in this session's transcript and is not delivered to external channels; call a channel's send API explicitly to notify] "
    <> job.prompt
  store.query(db, fn(connection) {
    store.transaction(connection, fn() {
      use advanced <- result.try(job.advance(
        connection,
        albedo_clock.system_seconds(),
      ))
      use <- bool.guard(!advanced, Ok(False))
      mail.post_input_in(
        connection,
        input.Input(
          job.session,
          input.Daemon("schedule"),
          mail_value.Input(mail_value.Typed),
          text,
          display,
          mail_value.Steer,
          input.Unkeyed,
        ),
      )
      |> result.map_error(input.refused_text)
    })
  })
}

fn advance(db: store.Store, job: extension.Due) -> Nil {
  case store.query(db, job.advance(_, albedo_clock.system_seconds())) {
    Ok(_) -> Nil
    Error(error) ->
      log.warning("schedule occurrence could not be advanced: " <> error)
  }
}

/// Tell `registry` that the session `id` waits on work that will wake it:
/// it starts, idle, and warms again.
pub fn rewarm(registry: Subject(Message), id: String) -> Nil {
  process.send(registry, Rewarm(id))
}

/// The parents of the sessions a restart resumes mid-turn.
fn waiting_parents(
  ledger: store.Store,
  saved: List(conversation.Info),
) -> List(String) {
  saved
  |> list.filter(fn(info) { conversation.resumable(info.stage) })
  |> list.filter_map(fn(info) {
    case families.get(storage.host(ledger), info.id) {
      Ok(Some(member)) if !member.closed -> Ok(member.parent)
      _ -> Error(Nil)
    }
  })
  |> list.unique
}

fn report_start_error(id: String, error: actor.StartError) -> Nil {
  let reason = case error {
    actor.InitFailed(reason) -> reason
    actor.InitTimeout -> "initialisation timed out"
    actor.InitExited(_) -> "initialiser exited"
  }
  log.warning("session " <> id <> " could not start: " <> reason)
}

fn activate(
  state: State,
  id: String,
) -> #(State, Result(session.Session, Refusal)) {
  case dict.get(state.sessions, id) {
    Error(_) -> #(state, Error(refusal.SessionNotFound))
    // An unloaded actor stops before its exit reaches this registry.
    Ok(#(info, worker)) ->
      case option.map(worker, fn(worker) { #(worker, session.alive(worker)) }) {
        Some(#(worker, True)) -> #(state, Ok(worker))
        _ -> start_or_adopt_session(state, id, info)
      }
  }
}

fn start_or_adopt_session(
  state: State,
  id: String,
  info: conversation.Info,
) -> #(State, Result(session.Session, Refusal)) {
  let started =
    session.live(id)
    |> option.to_result(Nil)
    |> result.lazy_or(fn() {
      session.start(state.host, info, state.config.home)
      |> result.map_error(fn(error) {
        report_start_error(info.id, error)
        Nil
      })
    })
  case started {
    Error(_) -> #(state, Error(refusal.Unavailable("session could not start")))
    Ok(worker) -> {
      watch(worker)
      #(
        State(
          ..state,
          sessions: dict.insert(state.sessions, id, #(info, Some(worker))),
        ),
        Ok(worker),
      )
    }
  }
}

/// A root peer, owned by its starter and handed a request as its first letter.
fn create_peer(
  state: State,
  caller: String,
  task: String,
  name: String,
  choice: child_models.Choice,
  cwd: String,
  role: String,
  requested_effort: Option(String),
  prompts_value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(AgentPlan, String) {
  let db = runtime.ledger(state.host)
  use #(cached, _) <- result.try(
    dict.get(state.sessions, caller)
    |> result.replace_error("session not found"),
  )
  let requested_cwd = case string.trim(cwd) {
    "" -> cached.cwd
    _ -> cwd
  }
  use workspace <- result.try(
    locations.workspace(requested_cwd)
    |> result.map_error(fn(failure) { failure.detail }),
  )
  use #(provider, selected_model) <- result.try(
    choice |> result.map_error(refusal.explain),
  )
  let efforts =
    session_provider.model_efforts(
      state.host,
      state.config.home,
      provider.name,
      selected_model,
    )
  use effort <- result.try(agent_effort(efforts, requested_effort))
  use _ <- result.try(
    session_provider.validate_effort(
      state.host,
      state.config.home,
      provider.name,
      selected_model,
      effort,
    )
    |> result.map_error(refusal.explain),
  )
  let info =
    session_info.Info(
      id: ids.random_hex(16),
      title: name,
      cwd: location.to_string(workspace),
      provider: provider.name,
      model: selected_model,
      protocol: provider.protocol,
      stage: session_info.Idle,
      last_assistant_at: None,
      effort: effort,
      fast: False,
      cyber_access: None,
      prompts: option.map(prompts_value, prompts.metadata),
      assistant_name:,
    )
  let role = string.trim(role)
  Ok(CreateAgent(
    commit: fn() {
      use _ <- result.try(
        conversation.create_peer(
          db,
          info,
          caller,
          role,
          prompts_value,
          assistant_name,
        )
        |> refusal.storage,
      )
      Ok(#(info, None))
    },
    // A peer's letter that cannot be posted leaves it started and idle.
    letter: fn(_) {
      let _posted =
        post_task(db, info.id, caller, mail_value.RequestLetter, task)
      Ok(Nil)
    },
    reply: fn(_) { agents.Started(info) },
  ))
}

/// A child of `parent`, linked, running, and handed its task.
fn create_child(
  state: State,
  parent: String,
  name: String,
  task: String,
  cwd: String,
  verifier: String,
  choice: child_models.Choice,
  requested_effort: Option(String),
  cyber_access: Option(String),
  prompts_value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(AgentPlan, String) {
  let db = runtime.ledger(state.host)
  use _ <- result.try(
    dict.get(state.sessions, parent)
    |> result.replace_error("session not found"),
  )
  use resolved_cwd <- result.try(case string.trim(cwd) {
    "" -> Ok("")
    given ->
      locations.workspace(given)
      |> result.map(location.to_string)
      |> result.map_error(fn(failure) { failure.detail })
  })
  use _ <- result.try(
    families.valid_name(name) |> result.map_error(families.name_text),
  )
  use #(provider, selected_model) <- result.try(
    choice |> result.map_error(refusal.explain),
  )
  let efforts =
    session_provider.model_efforts(
      state.host,
      state.config.home,
      provider.name,
      selected_model,
    )
  use effort <- result.try(agent_effort(efforts, requested_effort))
  use _ <- result.try(
    session_provider.validate_effort(
      state.host,
      state.config.home,
      provider.name,
      selected_model,
      effort,
    )
    |> result.map_error(refusal.explain),
  )
  let info =
    session_info.Info(
      id: ids.random_hex(16),
      title: name,
      cwd: resolved_cwd,
      stage: session_info.Idle,
      last_assistant_at: None,
      provider: provider.name,
      model: selected_model,
      protocol: provider.protocol,
      effort: effort,
      fast: False,
      cyber_access: cyber_access,
      prompts: option.map(prompts_value, prompts.metadata),
      assistant_name:,
    )
  Ok(CreateAgent(
    commit: fn() {
      conversation.create_child(
        db,
        info,
        parent,
        name,
        verifier,
        prompts_value,
        assistant_name,
      )
      |> result.map(fn(created) { #(created.0, Some(created.1)) })
    },
    // The letter is durable, so a failed hand-off is the dispatcher's.
    letter: fn(_) { post_task(db, info.id, parent, mail_value.Task, task) },
    reply: fn(member) {
      case member {
        Some(member) -> agents.Spawned(member)
        None -> agents.Started(info)
      }
    },
  ))
}

/// What the registry decided about an agent request. Creation and cleanup run
/// in the requesting process so the registry stays responsive.
pub opaque type AgentPlan {
  Answered(agents.Reply)
  CloseAgent(runtime.Runtime, String, String, Option(session.Session))
  CreateAgent(
    commit: fn() ->
      Result(#(conversation.Info, Option(identity.Member)), Refusal),
    letter: fn(conversation.Info) -> Result(Nil, String),
    reply: fn(Option(identity.Member)) -> agents.Reply,
  )
}

/// Posts an agent's first letter; the session it went to hears of it once it
/// commits.
fn post_task(
  db: store.Store,
  recipient: String,
  sender: String,
  kind: mail_value.Kind,
  task: String,
) -> Result(Nil, String) {
  use _ <- result.try(mail.post(
    db,
    mail.new_id(),
    recipient,
    Some(sender),
    families.name_of(storage.host(db), sender),
    kind,
    task,
  ))
  Ok(Nil)
}

/// Runs what the registry decided about an agent request, in the caller.
fn run_agent_plan(
  registry: Subject(Message),
  plan: AgentPlan,
) -> Result(agents.Reply, String) {
  case plan {
    Answered(reply) -> Ok(reply)
    CloseAgent(host, home, id, active) -> {
      use _ <- result.try(close_agent_session(host, home, id, active))
      Ok(agents.Closed)
    }
    CreateAgent(commit, letter, reply) -> {
      use #(info, member) <- result.try(
        commit() |> result.map_error(refusal.explain),
      )
      use _ <- result.try(
        call(registry, HoldAgent(info, member, _))
        |> result.map_error(refusal.explain),
      )
      use _ <- result.try(letter(info))
      Ok(reply(member))
    }
  }
}

fn close_agent_session(
  host: runtime.Runtime,
  home: String,
  id: String,
  active: Option(session.Session),
) -> Result(Nil, String) {
  case active {
    Some(active) -> {
      let outcome = session.close_agent(active)
      case session.alive(active) {
        True -> outcome
        False -> session.close_agent_kernel(host, home, id, None)
      }
    }
    None -> session.close_agent_kernel(host, home, id, None)
  }
}

fn agent_effort(
  efforts: List(types.Effort),
  requested: Option(String),
) -> Result(Option(String), String) {
  case requested {
    None -> Ok(Some("inherit"))
    Some(effort) ->
      case
        effort == "inherit"
        || effort == "default"
        || session_provider.lists_effort(efforts, effort)
      {
        True -> Ok(Some(effort))
        False ->
          case efforts {
            [] ->
              Error(
                "unsupported effort "
                <> effort
                <> "; this model does not support reasoning effort",
              )
            _ ->
              Error(
                "unsupported effort "
                <> effort
                <> "; available: "
                <> string.join(list.map(efforts, types.effort_name), ", "),
              )
          }
      }
  }
}

fn agent_op(
  state: State,
  op: agents.Op,
  choice: Option(child_models.Choice),
) -> #(State, Result(AgentPlan, String)) {
  let choice =
    option.unwrap(
      choice,
      Error(refusal.Unavailable("the model choice was not resolved")),
    )
  let worker = fn(id) {
    case dict.get(state.sessions, id) {
      Ok(#(_, Some(active))) -> Some(active)
      _ -> None
    }
  }
  case op {
    agents.Spawn(
      parent,
      name,
      task,
      _,
      effort,
      cwd,
      verifier,
      intent,
      prompt_values,
      assistant_name,
    ) -> #(
      state,
      create_child(
        state,
        parent,
        name,
        task,
        cwd,
        verifier,
        choice,
        effort,
        intent,
        prompt_values,
        assistant_name,
      ),
    )
    agents.Start(
      caller,
      task,
      name,
      _,
      cwd,
      role,
      effort,
      prompt_values,
      assistant_name,
    ) -> #(
      state,
      create_peer(
        state,
        caller,
        task,
        name,
        choice,
        cwd,
        role,
        effort,
        prompt_values,
        assistant_name,
      ),
    )
    agents.Running(id) -> #(
      state,
      Ok(Answered(agents.RunningState(bus.is_running(id)))),
    )
    // The registry never waits on a session. Interrupts run in their own
    // processes, and running state comes from the status cache.
    agents.Stop(id) -> {
      let running = bus.is_running(id)
      interrupt_if_running(worker(id), running)
      #(state, Ok(Answered(agents.Stopped(running))))
    }
    agents.Close(id) -> {
      // Close the durable family row before returning a kernel cleanup plan.
      // An in-flight mail admission must observe the closed gate.
      let closed = family.close(runtime.ledger(state.host), id)
      case closed {
        Ok(_) -> {
          bus.closed(id)
          // A closed agent never runs again: its accounts go back to the pool.
          account_pools.forget_session(id)
        }
        Error(_) -> Nil
      }
      #(
        state,
        closed
          |> result.replace(CloseAgent(
            state.host,
            state.config.home,
            id,
            worker(id),
          )),
      )
    }
    // The agents seam answers these itself; listing can wait on endpoints,
    // and a restart on the kernel.
    agents.Models(..) | agents.Switch(..) | agents.RestartKernel(..) -> #(
      state,
      Error("answered outside the registry"),
    )
  }
}

/// How the daemon ends once its drain does: the drain's line in the log, then
/// the VM's halt.
fn halt(line: String) -> Nil {
  io.println(line)
  lifecycle.shutdown()
}

/// The registry remembering a session, live or not.
fn holding(
  state: State,
  id: String,
  pair: #(conversation.Info, Option(session.Session)),
) -> State {
  State(..state, sessions: dict.insert(state.sessions, id, pair))
}

fn interrupt_if_running(active: Option(session.Session), running: Bool) -> Nil {
  case active, running {
    Some(active), True -> {
      let _interrupter =
        process.spawn_unlinked(fn() { session.interrupt(active) })
      Nil
    }
    _, _ -> Nil
  }
}

fn watch(worker: session.Session) -> Nil {
  case process.subject_owner(worker) {
    Ok(pid) -> {
      let _monitor = process.monitor(pid)
      Nil
    }
    Error(_) -> Nil
  }
}

/// The client identity names both the creation decision and the session. All
/// lookup and validation happen before resolving defaults for a first attempt.
fn create_identified(
  state: State,
  id: String,
  intent: session_creation.Intent,
  choice: Result(CreationSelection, Refusal),
) -> Creating {
  let db = runtime.ledger(state.host)
  let submitted = session_creation.encode(intent) |> json.to_string
  let operation =
    operations.Request(
      id,
      operations.fingerprint(submitted),
      operations.Create,
      id,
      None,
    )
  // An ACP creation is recovered by resending it: an identical retry of an
  // existing session returns its retained decision instead of a 412.
  let recovered = case intent {
    session_creation.AcpSession(..) -> operations.check(db, operation)
    _ -> Ok(None)
  }
  case recovered {
    Ok(Some(receipt)) -> Decided(Ok(receipt))
    Error(refusal.IdConflict) -> Decided(Error(refusal.CreationConflict))
    _ -> create_checked(state, db, id, intent, choice, submitted, operation)
  }
}

fn create_checked(
  state: State,
  db: store.Store,
  id: String,
  intent: session_creation.Intent,
  choice: Result(CreationSelection, Refusal),
  submitted: String,
  operation: operations.Request,
) -> Creating {
  // One snapshot: the commit runs in another request's process, so separate
  // reads could miss its session yet find its receipt, and answer this
  // request with that request's 201.
  let checked =
    store.snapshot(db, fn(snapshot) {
      use prior <- result.try(
        conversation.creation_in(snapshot, id) |> refusal.storage,
      )
      use _ <- result.try(case prior {
        Some(record) if record.deleted_at != None ->
          Error(refusal.SessionDeleted)
        _ ->
          case session_rows.info(snapshot, id) |> refusal.storage {
            Ok(Some(_)) -> Error(refusal.SessionExists)
            Ok(None) -> Ok(Nil)
            Error(error) -> Error(error)
          }
      })
      operations.check_in(snapshot, operation)
    })
  case checked {
    Error(reason) -> Decided(Error(reason))
    Ok(Some(receipt)) -> Decided(Ok(receipt))
    Ok(None) ->
      plan_identified_creation(
        state,
        db,
        id,
        intent,
        choice,
        submitted,
        operation,
      )
  }
}

fn plan_identified_creation(
  state: State,
  db: store.Store,
  id: String,
  intent: session_creation.Intent,
  choice: Result(CreationSelection, Refusal),
  submitted: String,
  operation: operations.Request,
) -> Creating {
  let prepared = {
    use selected <- result.try(choice)
    use info <- result.try(build_creation_info(state, db, id, intent, selected))
    Ok(#(info, selected.prompts, selected.assistant_name))
  }
  case prepared {
    Error(reason) ->
      Commit(fn() {
        session_creation.reject(
          db,
          operation,
          session_creation.rejection(reason),
        )
        |> result.map(fn(receipt) { #(receipt, False) })
      })
    Ok(#(info, prompts_value, assistant_name)) -> {
      let resolved = conversation.resolved_creation(info)
      let name = creation_intent_name(intent)
      let creation =
        conversation.Creation(
          operation,
          submitted,
          resolved,
          name,
          prompts_value,
          assistant_name,
        )
      Commit(fn() {
        commit_creation(
          db,
          runtime.followers(state.host),
          id,
          intent,
          info,
          creation,
          operation,
        )
      })
    }
  }
}

fn creation_intent_name(intent: session_creation.Intent) -> Option(String) {
  case intent {
    session_creation.NewSession(_, name, _, _, _, _, _, _, _)
    | session_creation.ForkSession(_, _, name)
    | session_creation.SideQuestionSession(_, _, name, _) -> name
    session_creation.ChildSession(_, _, name, _, _, _, _, _, _) -> Some(name)
    session_creation.AcpSession(..) -> None
  }
}

fn build_creation_info(
  state: State,
  db: store.Store,
  id: String,
  intent: session_creation.Intent,
  selected: CreationSelection,
) -> Result(conversation.Info, Refusal) {
  let prompts_value = selected.prompts
  let assistant_name = selected.assistant_name
  let choice = selected.model
  case intent {
    session_creation.NewSession(
      workspace,
      _name,
      provider_name,
      model,
      effort,
      _,
      cyber_access,
      _,
      _,
    ) ->
      build_new_session_info(
        state,
        id,
        workspace,
        provider_name,
        model,
        effort,
        cyber_access,
        choice,
        prompts_value,
        assistant_name,
      )
    session_creation.AcpSession(workspace, _, _) -> {
      use workspace <- result.try(
        locations.workspace(workspace) |> result.map_error(refusal.workspace),
      )
      use provider <- result.try(
        configuration.active(state.config.home)
        |> result.map_error(refusal.ProviderUnconfigured),
      )
      use effort <- result.try(selected_effort(
        state,
        provider.name,
        provider.model,
        None,
      ))
      Ok(session_info.Info(
        id,
        "new session",
        location.to_string(workspace),
        provider.name,
        provider.model,
        provider.protocol,
        session_info.Idle,
        None,
        effort,
        False,
        None,
        None,
        None,
      ))
    }
    session_creation.ForkSession(source, _, _name)
    | session_creation.SideQuestionSession(source, _, _name, _) -> {
      use above <- result.try(session_lookup.info(storage.host(db), source))
      Ok(
        session_info.Info(
          ..above,
          id: id,
          stage: session_info.Idle,
          last_assistant_at: None,
        ),
      )
    }
    session_creation.ChildSession(parent, address, _name, _, _, _, effort, _, _) -> {
      use above <- result.try(session_lookup.info(storage.host(db), parent))
      use _ <- result.try(
        families.valid_name(address)
        |> result.map_error(fn(failure) {
          refusal.ChildAddressInvalid(families.name_text(failure))
        }),
      )
      use #(provider, model) <- result.try(option.unwrap(
        choice,
        Error(refusal.Unavailable("the model choice was not resolved")),
      ))
      use effort <- result.try(selected_effort(
        state,
        provider.name,
        model,
        effort,
      ))
      Ok(
        session_info.Info(
          ..above,
          id: id,
          title: address,
          provider: provider.name,
          model: model,
          protocol: provider.protocol,
          stage: session_info.Idle,
          last_assistant_at: None,
          effort: effort,
          fast: False,
          cyber_access: None,
          prompts: option.map(prompts_value, prompts.metadata),
          assistant_name:,
        ),
      )
    }
  }
}

fn build_new_session_info(
  state: State,
  id: String,
  workspace: String,
  provider_name: Option(String),
  model: Option(String),
  effort: Option(String),
  cyber_access: Option(String),
  choice: Option(child_models.Choice),
  prompts_value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Result(conversation.Info, Refusal) {
  use workspace <- result.try(
    locations.workspace(workspace) |> result.map_error(refusal.workspace),
  )
  use provider <- result.try(resolve_creation_provider(
    state.config.home,
    choice,
    provider_name,
  ))
  use #(provider, model) <- result.try(case choice {
    Some(choice) -> choice
    None -> Ok(#(provider, option.unwrap(model, provider.model)))
  })
  use effort <- result.try(selected_effort(state, provider.name, model, effort))
  Ok(session_info.Info(
    id,
    "new session",
    location.to_string(workspace),
    provider.name,
    model,
    provider.protocol,
    session_info.Idle,
    None,
    effort,
    False,
    cyber_access,
    option.map(prompts_value, prompts.metadata),
    assistant_name,
  ))
}

fn resolve_creation_provider(
  home: String,
  choice: Option(child_models.Choice),
  provider_name: Option(String),
) -> Result(configuration.Provider, Refusal) {
  case choice {
    Some(Ok(#(provider, _))) -> Ok(provider)
    Some(Error(reason)) -> Error(reason)
    None ->
      case provider_name {
        Some(name) -> lookup_named_provider(home, name)
        None ->
          configuration.active(home)
          |> result.map_error(refusal.ProviderUnconfigured)
      }
  }
}

fn lookup_named_provider(
  home: String,
  name: String,
) -> Result(configuration.Provider, Refusal) {
  use profiles <- result.try(
    configuration.profiles(home)
    |> result.map_error(refusal.ProviderUnconfigured),
  )
  case
    list.find(profiles, fn(profile) {
      case profile {
        Ok(provider) -> provider.name == name
        Error(#(id, _)) -> id == name
      }
    })
  {
    Ok(Ok(provider)) -> Ok(provider)
    Ok(Error(#(_, reason))) -> Error(refusal.ProviderUnconfigured(reason))
    Error(_) -> Error(refusal.ProviderProfileUnknown)
  }
}

/// Commits a decided creation: whether a session now exists to hold, or the
/// receipt of a refusal.
fn commit_creation(
  db: store.Store,
  followers: List(follow.Follower),
  id: String,
  intent: session_creation.Intent,
  info: conversation.Info,
  creation: conversation.Creation,
  operation: operations.Request,
) -> Result(#(operations.Receipt, Bool), Refusal) {
  let result = case intent {
    session_creation.NewSession(context_window:, ..) ->
      conversation.create_identified(db, info, creation, context_window)
    session_creation.AcpSession(_, _, identities) ->
      conversation.create_acp_identified(
        db,
        info,
        creation,
        acp.encode_identities(identities) |> json.to_string,
      )
    session_creation.SideQuestionSession(source, _, _, exchange) -> {
      use promotion <- result.try(option.to_result(
        exchange,
        refusal.SideQuestionNotFound,
      ))
      history.fork_identified(
        db,
        followers,
        history.ForkCreation(source, id, promotion.checkpoint, creation, [
          types.User(promotion.question),
          types.Assistant(promotion.answer),
        ]),
      )
    }
    session_creation.ForkSession(source, checkpoint, _) -> {
      use checkpoint <- result.try(
        int.parse(checkpoint)
        |> result.replace_error(refusal.Unavailable("invalid checkpoint")),
      )
      history.fork_identified(
        db,
        followers,
        history.ForkCreation(source, id, checkpoint, creation, []),
      )
    }
    session_creation.ChildSession(
      parent,
      address,
      _,
      input_id,
      task,
      _,
      _,
      _,
      _,
    ) -> {
      let letter =
        mail_value.Letter(
          input_id,
          id,
          Some(parent),
          families.name_of(storage.host(db), parent),
          mail_value.Task,
          task,
          usage.now(),
        )
      let submitted =
        turn.Submission(
          mail.display(letter),
          mail.text(letter),
          "",
          turn.Mail(input_id, mail_value.Task),
          [],
          Some(input_id),
          Some(input_id),
          None,
          [],
          None,
        )
      let input = session_creation.task_input(input_id, id, task)
      use _ <- result.try(operations.validate_id(input_id, usage.now()))
      conversation.create_child_identified(
        db,
        conversation.ChildCreation(
          info,
          creation,
          parent,
          address,
          input,
          turn.encode(submitted),
          letter,
        ),
      )
    }
  }
  case result {
    Error(refusal.SessionExists) -> Error(refusal.SessionExists)
    Error(refusal.SessionDeleted) -> Error(refusal.SessionDeleted)
    Error(reason) ->
      session_creation.reject(db, operation, session_creation.rejection(reason))
      |> result.map(fn(receipt) { #(receipt, False) })
    Ok(receipt) -> Ok(#(receipt, True))
  }
}

/// Holds a session its creator committed, and starts a child on its task. A
/// retried creation of one already held keeps the session as it is.
fn created(state: State, id: String, intent: session_creation.Intent) -> State {
  let db = runtime.ledger(state.host)
  case
    dict.has_key(state.sessions, id),
    stored_history.get(storage.host(db), id)
  {
    False, Ok(info) -> {
      let state = holding(state, id, #(info, None))
      case intent {
        session_creation.ChildSession(parent, _, _, input_id, task, _, _, _, _) ->
          activate_created_child(state, db, id, parent, input_id, task)
        _ -> state
      }
    }
    _, _ -> state
  }
}

fn activate_created_child(
  state: State,
  db: store.Store,
  id: String,
  parent: String,
  input_id: String,
  task: String,
) -> State {
  case families.get(storage.host(db), id) {
    Ok(Some(member)) -> bus.spawned(member)
    _ -> Nil
  }
  bus.mailed(
    input_id,
    Some(parent),
    families.name_of(storage.host(db), parent),
    id,
    mail_value.Task,
    string.code_unit_size(task),
  )
  activate(state, id).0
}

fn selected_effort(
  state: State,
  provider: String,
  model: String,
  supplied: Option(String),
) -> Result(Option(String), Refusal) {
  use _ <- result.try(
    case
      string.trim(model) != ""
      && string.code_unit_size(model) <= 512
      && !string.contains(model, "\r")
      && !string.contains(model, "\n")
    {
      True -> Ok(Nil)
      False -> Error(refusal.ModelMissing)
    },
  )
  let efforts =
    session_provider.model_efforts(
      state.host,
      state.config.home,
      provider,
      model,
    )
  case supplied {
    None -> {
      use _ <- result.try(session_provider.validate_effort(
        state.host,
        state.config.home,
        provider,
        model,
        Some("inherit"),
      ))
      Ok(Some("inherit"))
    }
    Some("inherit") | Some("default") -> {
      use _ <- result.try(session_provider.validate_effort(
        state.host,
        state.config.home,
        provider,
        model,
        supplied,
      ))
      Ok(supplied)
    }
    Some(value) ->
      case session_provider.lists_effort(efforts, value) {
        True -> Ok(Some(value))
        False -> Error(refusal.EffortUnsupported)
      }
  }
}

pub fn chat_name_changed(registry: Subject(Message)) -> Nil {
  process.send(registry, ChatNameChanged)
}

/// Tells every held session that saved profiles were renamed or deleted (a
/// rename to `conversation.retired`), once the store already names the new
/// profiles.
pub fn rename_profiles(
  registry: Subject(Message),
  renames: List(#(String, String)),
) -> Nil {
  process.send(registry, RenameProfiles(renames))
}

/// Hold a session another path just created in the store.
pub fn adopt(registry: Subject(Message), id: String) -> Nil {
  process.send(registry, Adopt(id))
}

const call_timeout_ms = 15_000

fn call(
  registry: Subject(Message),
  make: fn(Subject(Result(a, Refusal))) -> Message,
) -> Result(a, Refusal) {
  actor_call.try_call(registry, call_timeout_ms, make)
  |> result.replace_error(refusal.Unavailable("session registry is unavailable"))
  |> result.flatten
}

/// The host is read from a table the open registry publishes; a closing or
/// absent registry has withdrawn it, and the actor then answers with its error.
pub fn host(registry: Subject(Message)) -> Result(runtime.Runtime, Refusal) {
  case published_host(registry) {
    Ok(host) -> Ok(host)
    Error(_) -> call(registry, Host)
  }
}

/// A session already running is answered from the live table, without the
/// registry actor; only a session that must start goes through it.
pub fn lookup(
  registry: Subject(Message),
  id: String,
) -> Result(session.Session, Refusal) {
  case published_host(registry), session.live(id) {
    Ok(_), Some(worker) -> Ok(worker)
    _, _ -> call(registry, Lookup(id, _))
  }
}

fn published_host(registry: Subject(Message)) -> Result(runtime.Runtime, Nil) {
  case process.subject_owner(registry) {
    Ok(pid) -> find_host(pid)
    Error(_) -> Error(Nil)
  }
}

/// The runtime host the registry serves, readable without a call to the
/// registry actor. It is published while the registry is open and withdrawn
/// when it begins to close, so a reader that finds nothing asks the actor,
/// which refuses. The table is `albedo_registry_host`.
fn hosts() -> keyed.Registry(process.Pid, runtime.Runtime) {
  keyed.new(atom.create("albedo_registry_host"))
}

fn publish_host(registry: process.Pid, host: runtime.Runtime) -> Nil {
  keyed.register(hosts(), registry, host)
}

fn withdraw_host(registry: process.Pid) -> Nil {
  keyed.forget(hosts(), registry)
}

fn find_host(registry: process.Pid) -> Result(runtime.Runtime, Nil) {
  keyed.lookup(hosts(), registry)
}

pub fn existing(
  registry: Subject(Message),
  id: String,
) -> Result(Option(session.Session), Refusal) {
  call(registry, Existing(id, _))
}

/// What the registry decided about a creation before any write.
pub opaque type Creating {
  Decided(Result(operations.Receipt, Refusal))
  /// The caller commits the creation itself, so the registry never waits on
  /// the disk; the flag says whether a session now exists to hold.
  Commit(fn() -> Result(#(operations.Receipt, Bool), Refusal))
}

/// Creation commits in the caller's process, waiting for the store as long
/// as it lives; the registry only decides and then holds the new session.
pub fn create_session_identified(
  registry: Subject(Message),
  id: String,
  creation: session_creation.Intent,
  choice: Result(CreationSelection, Refusal),
) -> Result(operations.Receipt, Refusal) {
  use creating <- result.try(
    call(registry, CreateIdentified(id, creation, choice, _)),
  )
  case creating {
    Decided(result) -> result
    Commit(write) -> {
      use #(receipt, made) <- result.try(write())
      case made {
        True ->
          call(registry, Created(id, creation, _)) |> result.replace(receipt)
        False -> Ok(receipt)
      }
    }
  }
}

pub fn list(
  registry: Subject(Message),
) -> Result(List(conversation.Info), String) {
  use host <- result.try(host(registry) |> result.map_error(refusal.explain))
  conversation.list(runtime.ledger(host))
}

pub fn logins(registry: Subject(Message)) -> Result(List(oauth.Login), String) {
  use host <- result.try(host(registry) |> result.map_error(refusal.explain))
  Ok(runtime.logins(host))
}
