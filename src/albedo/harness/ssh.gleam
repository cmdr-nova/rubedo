//// Remote hosts as albedo reaches them over ssh: one probe opens the
//// ControlMaster, checks python >= 3.11 and stages the bundle, and answers
//// what the host is. The daemon's kernels, the `/hosts` routes and the
//// model's own `remote.connect()` share the same control sockets.
//// robot-docs/kernel.md has the remote section.

import albedo/harness/kernel/environment
import albedo/harness/kernel/python_tree
import albedo/harness/process_name
import albedo/harness/sdk/port_program
import albedo_clock
import albedo_process/actor_call
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

/// A host that is ready for a kernel.
pub type Host {
  Host(
    target: String,
    os: String,
    arch: String,
    home: String,
    cpus: Int,
    commands: Commands,
  )
}

/// What the daemon runs on a host, built (and quoted) by albedo_ssh.py:
/// the ssh argv up to and including the target, then one of the complete
/// remote commands. Their inputs travel on stdin.
pub type Commands {
  Commands(
    argv: List(String),
    bridge: String,
    signal: String,
    remove: String,
    gather: String,
    /// `albedo_transfer_relay.py`: framed calls to the host's own daemon.
    relay: String,
    auth_sock: Option(String),
  )
}

pub type Failure {
  /// ssh needs a person: a passphrase, a second factor, a new host key.
  NeedsAuth(detail: String, control: String)
  Unreachable(String)
  Unsupported(String)
  /// The probe is still running.
  Warming
}

/// Seconds a caller that needs the host waits for its probe: connecting,
/// and staging the bundle the first time.
pub const boot_wait_ms = 150_000

/// The host, probed now unless a recent answer is cached.
pub fn ready(target: String, wait_ms: Int) -> Result(Host, Failure) {
  case probe(target, wait_ms) {
    Ok(answer) -> decoded(answer)
    Error(Nil) -> Error(Warming)
  }
}

/// The host as a recent probe found it, without waiting: a stale or missing
/// answer starts a probe in the background and reads as still warming.
pub fn known(target: String) -> Result(Host, Failure) {
  case peek(target) {
    Ok(answer) -> decoded(answer)
    Error(Nil) -> Error(Warming)
  }
}

/// The host's home directory, for resolving `host:~/x`.
pub fn home(target: String) -> Result(String, String) {
  ready(target, 30_000)
  |> result.map(fn(host) { host.home })
  |> result.map_error(describe(target, _))
}

/// What a refusal says about a host that is not ready.
pub fn describe(target: String, failure: Failure) -> String {
  case failure {
    NeedsAuth(detail, _) -> target <> " needs you to sign in: " <> detail
    Unreachable(detail) -> "can't reach " <> target <> ": " <> detail
    Unsupported(detail) -> target <> " can't run albedo's kernel: " <> detail
    Warming -> "still connecting to " <> target
  }
}

pub type Observation {
  Observation(
    target: String,
    state: String,
    detail: Option(String),
    host: Option(Host),
    control: Option(String),
    step: Option(String),
  )
}

/// Read cached facts without starting a probe, or explicitly start/join one.
pub fn observe(target: String, start: Bool) -> Observation {
  let #(answer, probing) = case observe_cached(target, start) {
    Ok(answer) -> #(decoded(answer), False)
    Error(probing) -> #(Error(Warming), probing)
  }
  case answer {
    Ok(host) -> Observation(target, "ready", None, Some(host), None, None)
    Error(NeedsAuth(detail, control)) ->
      Observation(target, "needs_auth", Some(detail), None, Some(control), None)
    Error(Unreachable(detail)) ->
      Observation(target, "unreachable", Some(detail), None, None, None)
    Error(Unsupported(detail)) ->
      Observation(target, "unsupported", Some(detail), None, None, None)
    Error(Warming) ->
      Observation(
        target,
        case probing {
          True -> "probing"
          False -> "unknown"
        },
        None,
        None,
        None,
        case probing {
          True ->
            case step(target) {
              "staging" -> Some("staging")
              _ -> None
            }
          False -> None
        },
      )
  }
}

/// The `Host` names of ~/.ssh/config and its includes, patterns left out.
pub fn config_hosts() -> List(String) {
  config_hosts_json()
  |> result.try(fn(answer) {
    json.parse(answer, decode.list(decode.string)) |> result.replace_error(Nil)
  })
  |> result.unwrap([])
}

fn decoded(answer: String) -> Result(Host, Failure) {
  let decoder = {
    use state <- decode.field("state", decode.string)
    use detail <- decode.optional_field("detail", "", decode.string)
    case state {
      "ready" -> {
        use target <- decode.field("host", decode.string)
        use os <- decode.field("os", decode.string)
        use arch <- decode.field("arch", decode.string)
        use home <- decode.field("home", decode.string)
        use cpus <- decode.field("cpus", decode.int)
        use commands <- decode.then(commands_decoder())
        decode.success(Ok(Host(target, os, arch, home, cpus, commands)))
      }
      "needs_auth" -> {
        use control <- decode.optional_field("control", "", decode.string)
        decode.success(Error(NeedsAuth(detail, control)))
      }
      "unsupported" -> decode.success(Error(Unsupported(detail)))
      _ -> decode.success(Error(Unreachable(detail)))
    }
  }
  json.parse(answer, decoder)
  |> result.unwrap(Error(Unreachable("the host probe answered badly")))
}

/// The commands for a host whose home is already known, without reaching
/// it: a kernel recorded there can be attached again once ssh is back.
pub fn offline(target: String, home: String) -> Result(Commands, String) {
  use answer <- result.try(
    local_commands(target, home)
    |> result.replace_error("albedo_ssh.py could not build the commands"),
  )
  json.parse(answer, commands_decoder())
  |> result.replace_error("albedo_ssh.py answered badly")
}

fn commands_decoder() -> decode.Decoder(Commands) {
  use argv <- decode.field("argv", decode.list(decode.string))
  use bridge <- decode.field("bridge", decode.string)
  use signal <- decode.field("signal", decode.string)
  use remove <- decode.field("remove", decode.string)
  use gather <- decode.field("gather", decode.string)
  use relay <- decode.field("relay", decode.string)
  use auth_sock <- decode.optional_field(
    "auth_sock",
    None,
    decode.optional(decode.string),
  )
  decode.success(Commands(
    argv,
    bridge,
    signal,
    remove,
    gather,
    relay,
    auth_sock,
  ))
}

/// One gather on the host (priv/python/albedo_gather.py): its snapshot for
/// a request, within the deadline.
pub fn gather(
  host: Host,
  request: Json,
  timeout_ms: Int,
) -> Result(String, String) {
  let commands = host.commands
  exec(
    commands.argv,
    commands.gather,
    commands.auth_sock,
    json.to_string(request) <> "\n",
    timeout_ms,
  )
  |> result.map_error(fn(why) {
    "gathering on " <> host.target <> " failed: " <> why
  })
}

/// One remote command over ssh, `input` written to its stdin: its stdout
/// once it exits 0 within `timeout_ms`, else why not.
fn exec(
  argv: List(String),
  command: String,
  auth_sock: Option(String),
  input: String,
  timeout_ms: Int,
) -> Result(String, String) {
  use port <- result.try(
    open_remote(argv, command, auth_sock, [
      port_program.Binary,
      port_program.ExitStatus,
      port_program.UseStdio,
      port_program.Hide,
    ]),
  )
  port_program.command(port, bit_array.from_string(input))
  collect(port, [], albedo_clock.monotonic_ms() + timeout_ms, None, <<>>)
}

/// Opens `command` on a remote host: `argv` is the ssh program and its
/// options, ending with the target. The child gets the daemon's cleaned
/// environment, with `auth_sock` as its `SSH_AUTH_SOCK` when given.
pub fn open_remote(
  argv: List(String),
  command: String,
  auth_sock: Option(String),
  settings: List(port_program.Setting),
) -> Result(Port, String) {
  let assert [ssh, ..options] = argv
  let environment = case auth_sock {
    Some(sock) -> [
      #(charlist.from_string("SSH_AUTH_SOCK"), dynamic_charlist(sock)),
      ..environment.clean()
    ]
    None -> environment.clean()
  }
  case port_program.find_executable(ssh) {
    Error(Nil) -> Error("ssh not found on PATH")
    Ok(executable) ->
      port_program.start(executable, [
        port_program.Args(list.append(options, [command])),
        port_program.Env(environment),
        ..settings
      ])
  }
}

fn dynamic_charlist(text: String) -> Dynamic {
  dynamic_from(charlist.from_string(text))
}

// ---------------------------------------------------------------------------
// The probe cache: what each host looked like when albedo last probed it,
// and the probes in flight. A ready answer is kept for a minute and a failure
// for five seconds. Asking again while a probe runs joins it instead of
// starting another.

const ready_ms = 60_000

const failed_ms = 5000

/// The helper's own probe and staging deadlines, and some.
const helper_ms = 170_000

/// How long a cache question other than `probe` waits for the cache.
const call_ms = 5000

type Message {
  Probe(target: String, reply: Subject(String))
  Peek(target: String, reply: Subject(Result(String, Nil)))
  Observe(target: String, refresh: Bool, reply: Subject(Result(String, Bool)))
  Step(target: String, reply: Subject(String))
  Probed(target: String, answer: String)
  Stepped(target: String, step: String)
}

type State {
  State(
    self: Subject(Message),
    /// Each host's last answer and the monotonic time it expires.
    hosts: Dict(String, #(String, Int)),
    /// Each running probe's waiting callers.
    running: Dict(String, List(Subject(String))),
    /// What each running probe is doing past connecting.
    steps: Dict(String, String),
  )
}

/// A fresh answer, or the one a probe started (or joined) now gives within
/// `wait_ms`. `Error(Nil)` means it is still warming.
fn probe(target: String, wait_ms: Int) -> Result(String, Nil) {
  actor_call.try_call(server(), wait_ms, Probe(target, _))
  |> result.replace_error(Nil)
}

/// The cached answer, without waiting: a stale or missing one starts a probe
/// and reads as still warming.
fn peek(target: String) -> Result(String, Nil) {
  process.call(server(), call_ms, Peek(target, _))
}

/// Cached facts and whether a probe is running. Only an explicit refresh
/// starts or joins a probe, discarding the previous answer first.
fn observe_cached(target: String, refresh: Bool) -> Result(String, Bool) {
  process.call(server(), call_ms, Observe(target, refresh, _))
}

/// What a running probe is doing past connecting: `staging` while it copies
/// albedo's bundle to the host, "" otherwise.
pub fn step(target: String) -> String {
  process.call(server(), call_ms, Step(target, _))
}

/// The `Host` names of ~/.ssh/config and its includes, as a JSON list.
fn config_hosts_json() -> Result(String, Nil) {
  helper(["hosts"], 15_000, None) |> result.replace_error(Nil)
}

/// The commands for a host whose home is known, built locally (no network).
fn local_commands(target: String, home: String) -> Result(String, Nil) {
  helper(["commands", target, home], 30_000, None)
  |> result.replace_error(Nil)
}

/// The cache, started by whichever caller needs it first. It is unlinked,
/// so it outlives that caller.
fn server() -> Subject(Message) {
  let name = server_name(atom.create("albedo_ssh"))
  case process.named(name) {
    Ok(_) -> Nil
    Error(Nil) -> {
      let started =
        actor.new_with_initialiser(5000, fn(self) {
          State(self, dict.new(), dict.new(), dict.new())
          |> actor.initialised
          |> actor.returning(self)
          |> Ok
        })
        |> actor.on_message(handle)
        |> actor.named(name)
        |> actor.start
      // A losing start finds the name taken; the winner serves.
      case started {
        Ok(actor.Started(pid:, ..)) -> process.unlink(pid)
        Error(_) -> Nil
      }
    }
  }
  process.named_subject(name)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Probe(target, reply) ->
      case fresh(state, target) {
        Ok(answer) -> {
          process.send(reply, answer)
          actor.continue(state)
        }
        Error(Nil) -> actor.continue(start(state, target, Some(reply)))
      }
    Peek(target, reply) ->
      case fresh(state, target) {
        Ok(answer) -> {
          process.send(reply, Ok(answer))
          actor.continue(state)
        }
        Error(Nil) -> {
          process.send(reply, Error(Nil))
          actor.continue(start(state, target, None))
        }
      }
    Observe(target, refresh, reply) -> {
      let state = case refresh {
        True ->
          start(
            State(..state, hosts: dict.delete(state.hosts, target)),
            target,
            None,
          )
        False -> state
      }
      process.send(reply, case fresh(state, target) {
        Ok(answer) -> Ok(answer)
        Error(Nil) -> Error(dict.has_key(state.running, target))
      })
      actor.continue(state)
    }
    Step(target, reply) -> {
      process.send(reply, dict.get(state.steps, target) |> result.unwrap(""))
      actor.continue(state)
    }
    Probed(target, answer) -> {
      dict.get(state.running, target)
      |> result.unwrap([])
      |> list.each(process.send(_, answer))
      actor.continue(
        State(
          ..state,
          hosts: dict.insert(state.hosts, target, #(
            answer,
            albedo_clock.monotonic_ms() + ttl(answer),
          )),
          running: dict.delete(state.running, target),
          steps: dict.delete(state.steps, target),
        ),
      )
    }
    Stepped(target, step) ->
      case dict.has_key(state.running, target) {
        True ->
          actor.continue(
            State(..state, steps: dict.insert(state.steps, target, step)),
          )
        False -> actor.continue(state)
      }
  }
}

fn fresh(state: State, target: String) -> Result(String, Nil) {
  case dict.get(state.hosts, target) {
    Ok(#(answer, until)) ->
      case until > albedo_clock.monotonic_ms() {
        True -> Ok(answer)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// Join the running probe of `target`, or start one.
fn start(
  state: State,
  target: String,
  waiter: Option(Subject(String)),
) -> State {
  let waiters = option.values([waiter])
  case dict.get(state.running, target) {
    Ok(earlier) ->
      State(
        ..state,
        running: dict.insert(
          state.running,
          target,
          list.append(waiters, earlier),
        ),
      )
    Error(Nil) -> {
      let server = state.self
      process.spawn_unlinked(fn() {
        process.send(server, Probed(target, run(target, server)))
      })
      State(..state, running: dict.insert(state.running, target, waiters))
    }
  }
}

fn ttl(answer: String) -> Int {
  let state = json.parse(answer, decode.at(["state"], decode.string))
  case state {
    Ok("ready") -> ready_ms
    _ -> failed_ms
  }
}

/// The probe's answer is its last line. A step line before it is passed on
/// to the cache as it arrives.
fn run(target: String, server: Subject(Message)) -> String {
  let stepped = fn(line) {
    case json.parse(line, decode.at(["step"], decode.string)) {
      Ok(step) -> process.send(server, Stepped(target, step))
      Error(_) -> Nil
    }
  }
  case helper(["probe", target], helper_ms, Some(stepped)) {
    Ok(output) ->
      case
        string.split(output, "\n")
        |> list.filter(fn(line) { line != "" })
        |> list.last
      {
        Ok(answer) -> answer
        Error(Nil) -> failed("albedo_ssh.py answered nothing")
      }
    Error(why) -> failed(why)
  }
}

fn failed(why: String) -> String {
  json.object([
    #("detail", json.string(why)),
    #("state", json.string("unreachable")),
  ])
  |> json.to_string
}

/// One run of `albedo_ssh.py` with `args`: its stdout, or why there is
/// none. Given `Some(on_line)`, each line goes to it as soon as it is
/// complete.
fn helper(
  args: List(String),
  wait_ms: Int,
  on_line: Option(fn(String) -> Nil),
) -> Result(String, String) {
  case python_tree.local_paths() {
    Error(python_tree.Unavailable(why)) -> Error(why)
    Ok(#(python, kernel)) -> {
      let script = filename_join(filename_dirname(kernel), "albedo_ssh.py")
      let executable = process_name.python(python, "ssh")
      let opened =
        port_program.start(executable, [
          port_program.Binary,
          port_program.ExitStatus,
          port_program.UseStdio,
          port_program.Hide,
          port_program.Args(["-u", script, ..args]),
          port_program.Env(environment.clean()),
        ])
      use port <- result.try(opened)
      collect(port, [], albedo_clock.monotonic_ms() + wait_ms, on_line, <<>>)
    }
  }
}

/// Reads the port until it exits or `deadline` passes. Without `on_line`
/// nothing is split, so a large one-line answer (a gather) is never copied
/// again per chunk.
fn collect(
  port: Port,
  output: List(BitArray),
  deadline: Int,
  on_line: Option(fn(String) -> Nil),
  partial: BitArray,
) -> Result(String, String) {
  case port_program.next(port, port_program.remaining(deadline)) {
    Ok(port_program.Data(data)) ->
      case on_line {
        None -> collect(port, [data, ..output], deadline, None, partial)
        Some(each) -> {
          let rest = lines(<<partial:bits, data:bits>>, each)
          collect(port, [data, ..output], deadline, on_line, rest)
        }
      }
    Ok(port_program.Exited(0)) ->
      Ok(unchecked_text(bit_array.concat(list.reverse(output))))
    Ok(port_program.Exited(status)) ->
      Error("albedo_ssh.py exited " <> int.to_string(status))
    Ok(_) -> collect(port, output, deadline, on_line, partial)
    Error(Nil) -> {
      port_program.close(port)
      Error("albedo_ssh.py timed out")
    }
  }
}

/// Hands every complete line in `bytes` to `each` and answers the
/// unfinished rest.
fn lines(bytes: BitArray, each: fn(String) -> Nil) -> BitArray {
  let assert [rest, ..complete] =
    list.reverse(binary_split(bytes, <<"\n">>, [Global]))
  list.each(list.reverse(complete), fn(line) { each(unchecked_text(line)) })
  rest
}

type SplitOption {
  Global
}

@external(erlang, "binary", "split")
fn binary_split(
  bytes: BitArray,
  pattern: BitArray,
  options: List(SplitOption),
) -> List(BitArray)

/// What the helper or remote command wrote, as text. It is not checked:
/// callers have always read the bytes the program wrote.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

@external(erlang, "gleam_stdlib", "identity")
fn dynamic_from(value: a) -> Dynamic

@external(erlang, "filename", "join")
fn filename_join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn filename_dirname(path: String) -> String

/// The cache's registered name, `albedo_ssh`, which every caller shares.
@external(erlang, "gleam_stdlib", "identity")
fn server_name(name: atom.Atom) -> process.Name(Message)
