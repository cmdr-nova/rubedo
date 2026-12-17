import albedo_clock
import albedo_ext_photon/config
import albedo_ext_photon/delivery
import albedo_ext_photon/ledger.{type Pair}
import albedo_http/route
import albedo_ports
import albedo_process/actor_call
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/helper_port
import albedo_sdk/host_resources
import albedo_sdk/log
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/selection
import albedo_sdk/storage
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

const tick_interval_ms = 1500

const backoff_limit_ms = 60_000

pub opaque type Manager {
  Manager(name: process.Name(Message))
}

pub fn new() -> Manager {
  Manager(process.new_name("albedo_photon_manager"))
}

pub type Opener =
  fn(List(#(String, String)), fn(String) -> Nil) ->
    Result(helper_port.Helper, String)

pub type SendReply =
  fn(storage.Storage, Pair, helper_port.Helper, String, String, Bool) ->
    Result(String, String)

@internal
pub type Deps {
  Deps(
    tick_ms: Int,
    read_config: fn() -> Option(config.Loaded),
    is_permitted: fn(Pair) -> Bool,
    read_threaded: fn() -> Bool,
    open_helper: Opener,
    send_reply: SendReply,
  )
}

@internal
pub type Snapshot {
  Snapshot(
    pair: Option(Pair),
    permitted: Bool,
    threaded_answers: Bool,
    ready: Bool,
    failures: Int,
    retry_at: Int,
    has_helper: Bool,
    has_sender: Bool,
    typing: Option(Bool),
  )
}

pub opaque type Message {
  Tick
  Reconcile(reply: Subject(Nil))
  SnapshotRequest(reply: Subject(Snapshot))
  Stop(reply: Subject(Nil))
  Line(generation: Int, line: String)
  Lookup(pair: Pair, reply: Subject(Option(helper_port.Helper)))
  /// A turn of `session` began. `isolated` names the inbox letter it
  /// answers when it reads one outside event alone.
  Began(session: String, isolated: Option(String))
  /// A turn of `session` ended, completed or not.
  Ended(session: String)
  Down(process.Down)
}

type Sender {
  Sender(pair: Pair, pid: Pid, monitor: Monitor)
}

type State {
  State(
    host: extension.Startup,
    deps: Deps,
    loaded: Option(config.Loaded),
    pair: Option(Pair),
    permitted: Bool,
    threaded_answers: Bool,
    ready: Bool,
    sender: Option(Sender),
    self: Subject(Message),
    /// Counts helpers started, so lines from a closed one are dropped.
    generation: Int,
    /// The pairing generation `ledger.publish_pairing` gave `pair`, once
    /// published. A helper starts only under one.
    published: Option(Int),
    /// The pairing generation the running helper was started under. Its
    /// events and replies commit only while that generation is published.
    helper_pairing: Int,
    helper: Option(helper_port.Helper),
    helper_monitor: Option(Monitor),
    failures: Int,
    retry_at: Int,
    /// The received message whose turn is running, while it has one.
    answering: Option(String),
    /// What the running helper last told Photon about typing. A new helper
    /// has told it nothing.
    typing: Option(Bool),
  )
}

/// Milliseconds to pause before restarting after `failures` consecutive helper
/// exits or open failures, doubling from 1 s up to 60 s.
pub fn backoff_ms(failures: Int) -> Int {
  use <- bool.guard(when: failures <= 0, return: 0)
  int.min(
    backoff_limit_ms,
    1000 * int.bitwise_shift_left(1, int.min(failures - 1, 6)),
  )
}

pub fn start(
  manager: Manager,
  host: extension.Startup,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  start_with(manager, host, default_deps(host))
}

@internal
pub fn start_with(
  manager: Manager,
  host: extension.Startup,
  deps: Deps,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send(self, Tick)
    let now = albedo_clock.monotonic_ms()
    Ok(
      actor.initialised(State(
        host: host,
        deps: deps,
        loaded: None,
        pair: None,
        permitted: False,
        threaded_answers: False,
        ready: False,
        sender: None,
        self: self,
        generation: 0,
        published: None,
        helper_pairing: 0,
        helper: None,
        helper_monitor: None,
        failures: 0,
        retry_at: now,
        answering: None,
        typing: None,
      ))
      |> actor.returning(self)
      |> actor.selecting(
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(Down),
      ),
    )
  })
  |> actor.named(manager.name)
  |> actor.on_message(handle)
  |> actor.start
}

fn default_deps(host: extension.Startup) -> Deps {
  let db = host.storage
  Deps(
    tick_ms: tick_interval_ms,
    read_config: config.load,
    is_permitted: fn(pair) {
      selection.deliverable(db, pair.session, "photon")
      && network.resolve(network.Extension("photon")) == Ok(route.Direct)
    },
    read_threaded: config.threaded_answers,
    open_helper: fn(env, on_line) {
      helper_port.open(
        host_resources.PythonScript(
          "runtime/services/albedo_photon.py",
          "photon-bridge",
          env,
          [
            albedo_ports.Line(65_536),
          ],
        ),
        on_line,
      )
    },
    send_reply: delivery.send_reserved,
  )
}

/// Project only the turn events the manager needs.
pub fn turn(session: String, event: extension.SessionEvent) -> Option(Message) {
  case event {
    extension.TurnStarted(isolated) -> Some(Began(session, isolated))
    extension.TurnEnded(_) -> Some(Ended(session))
    _ -> None
  }
}

/// Sends a turn event to the manager, dropping it if the manager is not
/// running.
pub fn observe(manager: Manager, message: Message) -> Nil {
  actor_call.try_send(process.named_subject(manager.name), message)
}

pub fn connected(
  manager: Manager,
  pair: Pair,
) -> Result(helper_port.Helper, String) {
  actor_call.try_call(process.named_subject(manager.name), 5000, Lookup(pair, _))
  |> result.replace_error("Photon manager is unavailable")
  |> result.try(fn(helper) {
    option.to_result(helper, "Photon is disconnected")
  })
}

@internal
pub fn reconcile(manager: Manager) -> Nil {
  let _reconciled =
    actor_call.try_call(process.named_subject(manager.name), 5000, Reconcile)
  Nil
}

@internal
pub fn snapshot(manager: Manager) -> Option(Snapshot) {
  actor_call.try_call(
    process.named_subject(manager.name),
    5000,
    SnapshotRequest,
  )
  |> option.from_result
}

@internal
pub fn stop(manager: Manager) -> Nil {
  let _stopped =
    actor_call.try_call(process.named_subject(manager.name), 5000, Stop)
  Nil
}

/// Photon does not promise to clear typing when the helper that set it
/// exits, so clear it before closing a live helper that turned it on.
fn disconnect(state: State) -> State {
  case state.helper_monitor {
    Some(mon) -> process.demonitor_process(mon)
    None -> Nil
  }
  case state.helper {
    Some(port) -> {
      case state.typing, process.is_alive(helper_port.pid(port)) {
        Some(True), True -> act(port, "typing", [#("on", json.bool(False))])
        _, _ -> Nil
      }
      helper_port.close(port)
    }
    None -> Nil
  }
  State(..state, helper: None, helper_monitor: None, ready: False, typing: None)
}

fn record_failure(state: State) -> State {
  let failures = state.failures + 1
  let pause = albedo_clock.delay_ms(backoff_ms(failures))
  State(
    ..state,
    failures: failures,
    retry_at: albedo_clock.monotonic_ms() + pause,
  )
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Lookup(pair, reply) -> handle_lookup(state, pair, reply)
    Tick -> {
      albedo_clock.send_after(state.self, state.deps.tick_ms, Tick)
      actor.continue(reconcile_tick(state))
    }
    Reconcile(reply) -> {
      let next = reconcile_tick(state)
      process.send(reply, Nil)
      actor.continue(next)
    }
    SnapshotRequest(reply) -> {
      process.send(
        reply,
        Snapshot(
          pair: state.pair,
          permitted: state.permitted,
          threaded_answers: state.threaded_answers,
          ready: state.ready,
          failures: state.failures,
          retry_at: state.retry_at,
          has_helper: option.is_some(state.helper),
          has_sender: option.is_some(state.sender),
          typing: state.typing,
        ),
      )
      actor.continue(state)
    }
    Stop(reply) -> {
      let _disconnected = disconnect(state)
      process.send(reply, Nil)
      actor.stop()
    }
    Line(generation, line) -> handle_line_message(state, generation, line)
    Began(session, isolated) -> answering(state, session, isolated)
    Ended(session) -> answering(state, session, None)
    Down(process.ProcessDown(monitor:, ..)) -> process_down(state, monitor)
    Down(process.PortDown(..)) -> actor.continue(state)
  }
}

fn handle_lookup(
  state: State,
  pair: Pair,
  reply: Subject(Option(helper_port.Helper)),
) -> actor.Next(State, Message) {
  let available = available_helper(state, pair)
  process.send(reply, case available {
    True -> state.helper
    False -> None
  })
  actor.continue(state)
}

fn handle_line_message(
  state: State,
  generation: Int,
  line: String,
) -> actor.Next(State, Message) {
  let next = case state.pair, state.helper {
    Some(pair), Some(port) if generation == state.generation ->
      handle_line(state, pair, port, line)
    _, _ -> state
  }
  actor.continue(next)
}

fn answering(
  state: State,
  session: String,
  isolated: Option(String),
) -> actor.Next(State, Message) {
  case state.pair {
    Some(pair) if pair.session == session ->
      State(
        ..state,
        answering: option.then(isolated, ledger.letter_guid(pair, _)),
      )
      |> show_typing
      |> actor.continue
    _ -> actor.continue(state)
  }
}

fn available_helper(state: State, pair: Pair) -> Bool {
  state.ready
  && state.permitted
  && state.pair == Some(pair)
  && state.published == Some(state.helper_pairing)
  && option.map(state.helper, fn(h) { process.is_alive(helper_port.pid(h)) })
  == Some(True)
}

fn process_down(
  state: State,
  monitor: process.Monitor,
) -> actor.Next(State, Message) {
  case state.helper_monitor, state.sender {
    Some(helper_mon), _ if helper_mon == monitor ->
      disconnect(state) |> record_failure |> actor.continue
    _, Some(sender) if sender.monitor == monitor -> {
      // A re-pairing while the reply was sent must not let the old
      // helper take the old chat's next queued reply.
      let cleared = refresh_config(State(..state, sender: None))
      let next = case
        cleared.ready && cleared.permitted,
        cleared.pair,
        cleared.helper
      {
        True, Some(pair), Some(helper) ->
          show_typing(cleared) |> drain(pair, helper)
        _, _, _ -> show_typing(cleared)
      }
      actor.continue(next)
    }
    _, _ -> actor.continue(state)
  }
}

fn reconcile_tick(state: State) -> State {
  let state = refresh_config(state)
  let state = refresh_permission(state)
  case state.permitted, state.loaded {
    True, Some(loaded) -> reconcile_connection(state, loaded)
    _, _ -> state
  }
}

/// Reads `photon.json` and publishes the pairing it names in SQLite under a
/// new generation when it changed, before any helper starts for it. Writes
/// for an older generation then refuse to commit.
fn refresh_config(state: State) -> State {
  let next_loaded = state.deps.read_config()
  let next_pair = option.map(next_loaded, config.loaded_pair)
  let now = albedo_clock.monotonic_ms()
  let state = case next_pair == state.pair, next_loaded == state.loaded {
    True, True -> state
    False, _ ->
      State(
        ..disconnect(state),
        loaded: next_loaded,
        pair: next_pair,
        published: None,
        permitted: False,
        failures: 0,
        retry_at: now,
        answering: None,
      )
    True, False ->
      State(
        ..disconnect(state),
        loaded: next_loaded,
        permitted: False,
        failures: 0,
        retry_at: now,
      )
  }
  publish(state)
}

/// Publishes `state.pair` when it has no generation yet. A failure leaves it
/// unpublished, so no helper starts until a later tick publishes it.
fn publish(state: State) -> State {
  case state.published {
    Some(_) -> state
    None ->
      case ledger.publish_pairing(state.host.storage, state.pair) {
        Ok(generation) -> State(..state, published: Some(generation))
        Error(reason) -> {
          log.warning("photon: pairing not published: " <> reason)
          state
        }
      }
  }
}

fn refresh_permission(state: State) -> State {
  case state.pair {
    None -> State(..disconnect(state), permitted: False)
    Some(pair) ->
      case state.deps.is_permitted(pair) {
        False ->
          State(
            ..disconnect(state),
            permitted: False,
            failures: 0,
            retry_at: albedo_clock.monotonic_ms(),
          )
        True -> {
          let threaded_answers = state.deps.read_threaded()
          State(..state, permitted: True, threaded_answers:)
        }
      }
  }
}

fn reconcile_connection(state: State, loaded: config.Loaded) -> State {
  let pair = config.loaded_pair(loaded)
  case state.helper {
    Some(helper) ->
      case process.is_alive(helper_port.pid(helper)) {
        False -> disconnect(state) |> record_failure
        True -> show_typing(state) |> drain(pair, helper)
      }
    None ->
      case
        option.is_some(state.published)
        && {
          state.failures == 0 || albedo_clock.monotonic_ms() >= state.retry_at
        }
      {
        False -> state
        True -> connect(state, loaded)
      }
  }
}

/// The chat shows the assistant typing while the turn for a received message
/// runs and no reply to it has reached Photon, and while any automatic answer
/// of the pairing waits in the outbox or is being sent. A later text's turn
/// therefore cannot hide an earlier answer that is still on its way. A helper
/// that has told Photon nothing yet, such as one started after a restart,
/// tells it the current state, clearing one a previous helper left.
fn show_typing(state: State) -> State {
  case state.ready, state.helper, state.pair {
    True, Some(helper), Some(pair) -> {
      let sending_here = case state.sender {
        Some(Sender(owner, pid, _)) if owner == pair -> process.is_alive(pid)
        _ -> False
      }
      let wanted =
        sending_here
        || case ledger.reply_state(state.host.storage, pair, state.answering) {
          Ok(#(sent, queued)) ->
            queued || { option.is_some(state.answering) && !sent }
          Error(_) -> False
        }
      case state.typing == Some(wanted) {
        True -> state
        False -> {
          act(helper, "typing", [#("on", json.bool(wanted))])
          State(..state, typing: Some(wanted))
        }
      }
    }
    _, _, _ -> state
  }
}

/// A chat action is best effort: it takes no reservation and returns no
/// receipt. The helper runs actions in order and logs a failure by name.
fn act(
  helper: helper_port.Helper,
  action: String,
  fields: List(#(String, json.Json)),
) -> Nil {
  helper_port.notify(helper, [
    #("op", json.string("action")),
    #("action", json.string(action)),
    ..fields
  ])
}

fn handle_line(
  state: State,
  pair: Pair,
  helper: helper_port.Helper,
  line: String,
) -> State {
  use <- bool.lazy_guard(!state.permitted, fn() { disconnect(state) })
  case json.parse(line, decode.field("type", decode.string, decode.success)) {
    Ok("ready") ->
      State(
        ..state,
        ready: True,
        failures: 0,
        retry_at: albedo_clock.monotonic_ms(),
        typing: None,
      )
      |> show_typing
      |> drain(pair, helper)
    Ok("event") -> handle_event_line(state, pair, helper, line)
    _ -> disconnect(state) |> record_failure
  }
}

fn handle_event_line(
  state: State,
  pair: Pair,
  helper: helper_port.Helper,
  line: String,
) -> State {
  // `photon setup` can pair another session or line at any moment, while
  // this helper still reads the old chat. The reread here publishes a new
  // pairing it finds, which stops this helper. The ledger then records
  // the event only while the helper's generation is still published,
  // checked inside the recording transaction. A refused event is not
  // acknowledged, the helper goes, and the next helper replays the event
  // only when it belongs to the current pairing.
  let current = refresh_config(state)
  use <- bool.guard(
    when: current.pair != Some(pair)
      || option.is_none(current.helper)
      || current.published != Some(current.helper_pairing),
    return: current,
  )
  case accept(current, pair, line) {
    Ok(Some(sequence)) -> {
      helper_port.notify(helper, [
        #("op", json.string("ack")),
        #("sequence", json.int(sequence)),
      ])
      current
    }
    // Another generation is published: publish this pairing again
    // before the next helper starts.
    Ok(None) -> State(..disconnect(current), published: None) |> refresh_config
    Error(_) -> disconnect(current) |> record_failure
  }
}

fn drain(state: State, pair: Pair, helper: helper_port.Helper) -> State {
  use <- bool.guard(!state.ready, state)
  case ledger.take_read(state.host.storage, pair) {
    Ok(True) -> act(helper, "read", [])
    _ -> Nil
  }
  let state = case state.sender {
    Some(sender) ->
      case process.is_alive(sender.pid) {
        True -> state
        False -> {
          process.demonitor_process(sender.monitor)
          State(..state, sender: None)
        }
      }
    None -> state
  }
  use <- bool.guard(option.is_some(state.sender), state)
  // A helper started under an older pairing sends nothing.
  use <- bool.guard(state.published != Some(state.helper_pairing), state)
  case ledger.claim_queued(state.host.storage, pair, state.helper_pairing) {
    Ok(Some(#(guid, text))) ->
      spawn_reply_sender(state, pair, helper, guid, text)
    _ -> state
  }
}

fn spawn_reply_sender(
  state: State,
  pair: Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
) -> State {
  let db = state.host.storage
  let thread = state.threaded_answers
  let send_reply = state.deps.send_reply
  let pid =
    network_context.spawn_unlinked(fn() {
      run_reply_sender(send_reply, db, pair, helper, guid, text, thread)
    })
  let monitor = process.monitor(pid)
  State(..state, sender: Some(Sender(pair, pid, monitor)))
}

fn run_reply_sender(
  send_reply: SendReply,
  db: storage.Storage,
  pair: Pair,
  helper: helper_port.Helper,
  guid: String,
  text: String,
  thread: Bool,
) -> Nil {
  case
    albedo_protect.attempt(fn() {
      send_reply(db, pair, helper, guid, text, thread)
    })
  {
    Ok(Ok(_)) -> Nil
    Ok(Error(reason)) -> log.warning("photon: automatic reply: " <> reason)
    Error(crash) -> log.error("photon: automatic reply crashed: " <> crash)
  }
}

fn connect(state: State, loaded: config.Loaded) -> State {
  let pair = config.loaded_pair(loaded)
  let generation = state.generation + 1
  let self = state.self
  let opened = {
    use after <- result.try(ledger.cursor(state.host.storage, pair))
    use helper <- result.map(
      state.deps.open_helper(config.loaded_environment(loaded), fn(line) {
        process.send(self, Line(generation, line))
      }),
    )
    helper_port.notify(helper, [
      #("op", json.string("start")),
      #("sequence", json.nullable(after, json.int)),
      #(
        "limits",
        json.object([
          #("frame", json.int(helper_port.max_line_bytes)),
          #("text", json.int(ledger.max_text_bytes())),
          #("guid", json.int(ledger.max_guid_bytes)),
        ]),
      ),
    ])
    helper
  }
  case opened {
    Ok(helper) -> {
      let monitor = process.monitor(helper_port.pid(helper))
      State(
        ..state,
        generation:,
        helper_pairing: option.unwrap(state.published, 0),
        helper: Some(helper),
        helper_monitor: Some(monitor),
        ready: False,
      )
    }
    Error(_) ->
      State(
        ..state,
        generation:,
        helper: None,
        helper_monitor: None,
        ready: False,
      )
      |> record_failure
  }
}

/// The event's sequence once recorded, or `None` when the pairing changed
/// before its transaction and nothing was recorded.
fn accept(
  state: State,
  pair: Pair,
  line: String,
) -> Result(Option(Int), String) {
  use #(sequence, message) <- result.try(
    json.parse(line, {
      use kind <- decode.field("type", decode.string)
      use sequence <- decode.field("sequence", decode.int)
      use message <- decode.field(
        "message",
        decode.optional({
          use guid <- decode.field("guid", decode.string)
          use text <- decode.field("text", decode.string)
          use images <- decode.optional_field(
            "images",
            [],
            decode.list(decode.string),
          )
          decode.success(ledger.Received(ledger.Text(guid, text, images)))
        }),
      )
      // The helper could not fit the text in a line, or its GUID is over
      // the limit it received in `start`.
      use lost <- decode.optional_field("lost", False, decode.bool)
      let message = case lost {
        True -> Some(ledger.Lost)
        False -> message
      }
      case kind == "event" && sequence >= 0 {
        True -> decode.success(#(sequence, message))
        False -> decode.failure(#(0, None), "Photon event")
      }
    })
    |> result.replace_error("invalid photon event"),
  )
  use recorded <- result.map(ledger.receive_event(
    state.host.storage,
    state.host.inbox,
    pair,
    state.helper_pairing,
    sequence,
    message,
  ))
  case recorded {
    True -> Some(sequence)
    False -> None
  }
}
