//// One signal helper (`albedo_signal.py --serve`) for the daemon, started by
//// the first stop and ended after a quiet minute.
////
//// A stop needs an interpreter that checks and ends process groups. Starting
//// a fresh one for every stop competes with the kernel boots that saturate the
//// machine during a burst, so while stops keep coming the daemon keeps one
//// running and sends it requests. The wait for an answer starts when the
//// helper has the request, so interpreter start has its own, longer budget.

import albedo/harness/process_name as python_name
import albedo/harness/sdk/term_codec
import albedo_protect
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/result

/// The budget for starting the helper and for it to take a request.
const startup_ms = 20_000

/// How long the helper waits for another request before it exits.
const idle_ms = 60_000

/// The helper's longest stdout line.
const line_bytes = 1_048_576

/// What one termination request came to.
pub type Answer {
  /// The helper's decoded answer, a JSON object.
  Answered(Dynamic)
  /// The helper failed or did not answer in time.
  Failed(String)
  /// No helper can run here. The caller starts a one-shot helper instead.
  Unavailable
}

/// The answer to one termination request, a JSON object as text. `wait`
/// bounds the helper's work once it has the request.
pub fn request(request: String, wait: Int) -> Answer {
  request_retrying(request, wait, 1)
}

fn request_retrying(request: String, wait: Int, retries: Int) -> Answer {
  case ensure() {
    Error(Nil) -> Unavailable
    Ok(server) ->
      case call(server, request, wait) {
        // It exited, idle, as the request arrived: start another once.
        Error(Nil) if retries > 0 -> request_retrying(request, wait, retries - 1)
        Error(Nil) -> Failed("termination helper exited")
        Ok(answer) -> answer
      }
  }
}

// Client.

type Reply {
  Accepted
  Reply(Dynamic)
  Exited
}

type Command {
  Request(reply: Subject(Reply), request: String)
  Expired(reply: Subject(Reply))
}

/// `Error(Nil)` when the server died before it took the request.
fn call(server: Pid, request: String, wait: Int) -> Result(Answer, Nil) {
  let reply = process.new_subject()
  let monitor = process.monitor(server)
  process.send(commands(server), Request(reply, request))
  let first =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let answer = case process.selector_receive(first, startup_ms) {
    Ok(Ok(Accepted)) -> Ok(answered(server, reply, monitor, wait))
    Ok(Ok(other)) -> Ok(received(other))
    Ok(Error(Nil)) -> Error(Nil)
    Error(Nil) -> {
      process.send(commands(server), Expired(reply))
      Ok(Failed("termination helper did not start"))
    }
  }
  process.demonitor_process(monitor)
  answer
}

fn answered(
  server: Pid,
  reply: Subject(Reply),
  monitor: process.Monitor,
  wait: Int,
) -> Answer {
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  case process.selector_receive(selector, wait) {
    Ok(Ok(other)) -> received(other)
    Ok(Error(Nil)) -> Failed("termination helper exited")
    Error(Nil) -> {
      process.send(commands(server), Expired(reply))
      Failed("termination helper timed out")
    }
  }
}

fn received(reply: Reply) -> Answer {
  case reply {
    Reply(answer) -> Answered(answer)
    // An acceptance repeated by the ready line, or the helper's exit.
    Accepted | Exited -> Failed("termination helper exited")
  }
}

fn ensure() -> Result(Pid, Nil) {
  let found = whereis(name())
  case is_pid(found) {
    True -> Ok(unsafe_pid(found))
    False -> start()
  }
}

type Started {
  Started
  Taken
  NotStarted
}

fn start() -> Result(Pid, Nil) {
  let started = process.new_subject()
  let pid = process.spawn_unlinked(fn() { init(started) })
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select_map(started, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let outcome = process.selector_receive(selector, startup_ms)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ok(Started)) -> Ok(pid)
    Ok(Ok(Taken)) -> ensure()
    Ok(Ok(NotStarted)) | Ok(Error(Nil)) -> Error(Nil)
    Error(Nil) -> {
      process.kill(pid)
      Error(Nil)
    }
  }
}

// Server.

fn init(started: Subject(Started)) -> Nil {
  process.trap_exits(True)
  case albedo_protect.attempt(fn() { register(name(), process.self()) }) {
    Error(_) -> process.send(started, Taken)
    Ok(_) ->
      case open() {
        Ok(port) -> {
          process.send(started, Started)
          serve(State(port, False, 0, dict.new(), <<>>))
        }
        Error(Nil) -> process.send(started, NotStarted)
      }
  }
}

fn open() -> Result(Port, Nil) {
  use #(python, script) <- result.try(
    local_paths() |> result.replace_error(Nil),
  )
  let helper = join(dirname(script), "albedo_signal.py")
  let executable = process_name(python, charlist.from_string("signal"))
  albedo_protect.attempt(fn() {
    open_port(SpawnExecutable(executable), [
      Binary,
      ExitStatus,
      UseStdio,
      Line(line_bytes),
      Args(["-u", helper, "--serve"]),
      Env(clean_environment()),
    ])
  })
  |> result.replace_error(Nil)
}

/// `ready` is true once the helper printed its ready line. Requests written
/// earlier wait in its stdin. `pending` maps a request id to its caller.
type State {
  State(
    port: Port,
    ready: Bool,
    next: Int,
    pending: Dict(Int, Subject(Reply)),
    partial: BitArray,
  )
}

type Message {
  Command(Command)
  Part(BitArray)
  Whole(BitArray)
  PortExited
  Ignored
}

fn serve(state: State) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(server_subject(process.self()), Command)
    |> process.select_record(tag: state.port, fields: 1, mapping: port_message)
    |> process.select_other(exit_message(state.port, _))
  let message = case dict.is_empty(state.pending) {
    True -> process.selector_receive(selector, idle_ms)
    False -> Ok(process.selector_receive_forever(selector))
  }
  case message {
    Error(Nil) -> stop(state.port)
    Ok(Command(Request(reply, request))) -> {
      let id = state.next + 1
      port_command(state.port, [
        <<"{\"id\":":utf8>>,
        <<int.to_string(id):utf8>>,
        <<",\"request\":":utf8>>,
        <<request:utf8>>,
        <<"}\n":utf8>>,
      ])
      case state.ready {
        True -> process.send(reply, Accepted)
        False -> Nil
      }
      serve(
        State(..state, next: id, pending: dict.insert(state.pending, id, reply)),
      )
    }
    Ok(Command(Expired(reply))) -> {
      let rest = dict.filter(state.pending, fn(_, waiting) { waiting != reply })
      // A helper that overran its budget with nothing else in flight may be
      // wedged: end it, and the next request starts another.
      case dict.is_empty(rest) {
        True -> stop(state.port)
        False -> serve(State(..state, pending: rest))
      }
    }
    Ok(Part(part)) ->
      serve(State(..state, partial: bit_array.append(state.partial, part)))
    Ok(Whole(line)) ->
      handle(
        State(..state, partial: <<>>),
        bit_array.append(state.partial, line),
      )
    Ok(PortExited) -> fail(state.pending)
    Ok(Ignored) -> serve(state)
  }
}

type Line {
  Ready
  Answer(id: Int, answer: Dynamic)
  Unknown
}

fn handle(state: State, line: BitArray) -> Nil {
  let decoder =
    decode.one_of(
      decode.field("ready", decode.bool, fn(ready) {
        case ready {
          True -> decode.success(Ready)
          False -> decode.failure(Unknown, "ready")
        }
      }),
      [
        {
          use id <- decode.field("id", decode.int)
          use answer <- decode.field("answer", decode.dynamic)
          decode.success(Answer(id, answer))
        },
      ],
    )
  case json.parse_bits(line, decoder) |> result.unwrap(Unknown) {
    Ready -> {
      dict.each(state.pending, fn(_, reply) { process.send(reply, Accepted) })
      serve(State(..state, ready: True))
    }
    Answer(id, answer) ->
      case dict.get(state.pending, id) {
        Ok(reply) -> {
          process.send(reply, Reply(answer))
          serve(State(..state, pending: dict.delete(state.pending, id)))
        }
        Error(Nil) -> serve(state)
      }
    Unknown -> serve(state)
  }
}

/// The helper ended: every caller still waiting hears that, and the next
/// request starts a new one.
fn fail(pending: Dict(Int, Subject(Reply))) -> Nil {
  dict.each(pending, fn(_, reply) { process.send(reply, Exited) })
}

/// Closing a port alone does not end its program, so the helper is killed by
/// its OS pid.
fn stop(port: Port) -> Nil {
  let os_pid =
    port_info(port, atom.create("os_pid"))
    |> decode.run(decode.at([1], decode.int))
  let _ = albedo_protect.attempt(fn() { port_close(port) })
  case os_pid {
    Ok(pid) -> {
      let _ = os_cmd(charlist.from_string("kill -9 " <> int.to_string(pid)))
      Nil
    }
    Error(_) -> Nil
  }
}

fn port_message(message: Dynamic) -> Message {
  let line = {
    use kind <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case atom.to_string(kind) {
      "eol" -> decode.success(Whole(bytes))
      "noeol" -> decode.success(Part(bytes))
      _ -> decode.failure(Ignored, "line")
    }
  }
  let event = {
    use tag <- decode.field(0, atom.decoder())
    case atom.to_string(tag) {
      "data" -> decode.field(1, line, decode.success)
      "exit_status" -> decode.success(PortExited)
      _ -> decode.failure(Ignored, "port message")
    }
  }
  decode.run(message, decode.at([1], event)) |> result.unwrap(Ignored)
}

/// The port's `{'EXIT', Port, _}`. Any other mail is not this server's.
fn exit_message(port: Port, message: Dynamic) -> Message {
  let exit = atom.to_dynamic(atom.create("EXIT"))
  case term_codec.tuple(message) {
    Ok([tag, from, _]) if tag == exit ->
      case from == port_to_dynamic(port) {
        True -> PortExited
        False -> Ignored
      }
    _ -> Ignored
  }
}

fn name() -> Atom {
  atom.create("albedo_signals")
}

fn commands(server: Pid) -> Subject(Command) {
  process.unsafely_create_subject(server, atom.to_dynamic(name()))
}

fn server_subject(self: Pid) -> Subject(Command) {
  commands(self)
}

type PortName {
  SpawnExecutable(String)
}

/// `open_port` settings, spelled as the Erlang terms they encode.
type Setting {
  Binary
  ExitStatus
  UseStdio
  Line(Int)
  Args(List(String))
  Env(List(#(Charlist, Dynamic)))
}

@external(erlang, "erlang", "open_port")
fn open_port(name: PortName, settings: List(Setting)) -> Port

@external(erlang, "erlang", "port_command")
fn port_command(port: Port, data: List(BitArray)) -> Bool

@external(erlang, "erlang", "port_close")
fn port_close(port: Port) -> Bool

@external(erlang, "erlang", "port_info")
fn port_info(port: Port, item: Atom) -> Dynamic

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

@external(erlang, "erlang", "register")
fn register(name: Atom, pid: Pid) -> Bool

@external(erlang, "erlang", "whereis")
fn whereis(name: Atom) -> Dynamic

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_pid(value: Dynamic) -> Pid

@external(erlang, "gleam_stdlib", "identity")
fn port_to_dynamic(port: Port) -> Dynamic

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "albedo@harness@kernel@python_tree", "local_paths")
fn local_paths() -> Result(#(String, String), Dynamic)

fn process_name(python: String, role: Charlist) -> String {
  python_name.python(python, charlist.to_string(role))
}

@external(erlang, "albedo@harness@kernel@environment", "clean")
fn clean_environment() -> List(#(Charlist, Dynamic))
