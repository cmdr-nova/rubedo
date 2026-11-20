//// The host passes an extension only the capabilities it declares in
//// `uses`, even where it builds one context for every extension. A gate
//// that let an undeclared capability through, or denied a declared one,
//// would make the declaration meaningless or break the extension. No daemon
//// scenario reaches the gate: every shipped extension declares what it
//// uses, so only a fixture extension can be refused.

import albedo/composition/composition
import albedo/composition/selection
import albedo/history/conversation
import albedo/kernel
import albedo/kernel/base
import albedo/kernel/jobs
import albedo/kernel/journal
import albedo/kernel/resources
import albedo/session/family as core_family
import albedo/session/inbox
import albedo/storage/core_store
import albedo/storage/mail
import albedo/storage/transcript_text
import albedo/transfer/moves
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_ext_agents/sessions as agent_sessions
import albedo_ext_mcp/extension as mcp
import albedo_lcm/graph
import albedo_model as types
import albedo_sdk/capabilities
import albedo_sdk/capability
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/family
import albedo_sdk/follow
import albedo_sdk/history
import albedo_sdk/host
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/mail as sdk_mail
import albedo_sdk/request_history as requests
import albedo_sdk/search
import albedo_sdk/session_control
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/transcript
import albedo_sdk/transfer
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleeunit/should
import mist
import sqlight

/// What a fixture extension saw: the stage and what its capability answered.
type Seen =
  process.Subject(#(String, Result(String, String)))

/// Every capability the fixture reads.
const all = [
  capability.SessionControl,
  capability.SessionState,
  capability.Providers,
  capability.Invalidate,
  capability.EditorOverlay,
  capability.Upstream,
]

/// An extension whose startup, route, preparation, and service each read a
/// capability and report what it answered, declaring only `uses`.
fn reporting(
  name: String,
  uses: List(capability.Capability),
  seen: Seen,
) -> extension.Extension {
  let report = fn(stage, outcome) {
    process.send(seen, #(name <> " " <> stage, outcome))
  }
  let ran = fn(outcome: Result(a, String)) {
    case outcome {
      Ok(_) -> Ok("ran")
      Error(reason) -> Error(reason)
    }
  }
  extension.Extension(
    name,
    name,
    [],
    [
      extension.StartupPlugin(fn(startup) {
        startup.invalidate([name], [], False)
        Ok([])
      }),
      extension.ToolPlugin("", [], [], [
        #(name, fn(context: host.Context, _, _) {
          report("control", ran(context.control(session_control.Running("s"))))
          report(
            "state",
            ran(
              context.session_state.state(command.Accounts)
              |> result.map_error(command.state_error_text),
            ),
          )
          report(
            "providers",
            Ok(case context.searches {
              [] -> "none"
              _ -> "some"
            }),
          )
          Ok(json.null())
        }),
      ]),
      extension.OwnedManagedPlugin(fn(preparation) {
        report("overlay", ran(preparation.editor_overlay()))
        Ok(None)
      }),
      extension.ServicePlugin(
        extension.Service(
          fn(_, _) { extension.Admission(extension.DaemonToken, 0) },
          fn(daemon, _, _, _) {
            report("upstream", ran(daemon.upstream("p", "m", "s")))
            response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
          },
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

fn heard(seen: Seen) -> #(String, Result(String, String)) {
  let assert Ok(value) = process.receive(seen, 1000)
  value
}

/// Extensions that share a directory declare their own capabilities: only
/// `editor-mcp` resolves an editor's overlay, so the gate denies it to
/// `mcp`.
pub fn extensions_in_one_directory_declare_their_own_capabilities_test() -> Nil {
  extension.declares(mcp.configured_extension(), capability.EditorOverlay)
  |> should.be_false
  extension.declares(mcp.editor_extension(), capability.EditorOverlay)
  |> should.be_true
}

pub fn the_host_denies_capabilities_an_extension_does_not_declare_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let seen = process.new_subject()
  let invalidated = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [reporting("open", all, seen), reporting("closed", [], seen)],
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(names, _, _) { process.send(invalidated, names) },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  // Only the extension that declares Invalidate reaches the host's callback.
  process.receive(invalidated, 1000) |> should.equal(Ok(["open"]))
  process.receive(invalidated, 100) |> should.equal(Error(Nil))

  let composed =
    composition.compose(
      base.contribution(),
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let #(stage, overlay) = heard(seen)
  stage |> should.equal("open overlay")
  overlay |> should.not_equal(Error("open does not declare editor_overlay"))
  heard(seen)
  |> should.equal(#(
    "closed overlay",
    Error("closed does not declare editor_overlay"),
  ))

  // One context for the whole composition, as the kernel's routes get.
  let context =
    host.Context(
      inbox.extension_inbox(),
      mail.letters(),
      "s",
      "/tmp",
      [coerce(1)],
      worktree.capability([], [follower()]),
      [],
      fn(_) { Nil },
      fn(_, _, _) { Error("no shell output") },
      fn(_, _, _) { Error("no mail") },
      fn(_, _, _) { Ok(None) },
      fn(_, _) { Ok(None) },
      command.Context(fn(_) { Ok(json.null()) }, "s"),
      fn(_) { Ok(session_control.RunningState(True)) },
      resources.capability(),
      worktree.origins(),
      extension.unscoped(ledger),
    )
  let assert Ok(#(_, open)) = find_route(composition.routes(composed), "open")
  let assert Ok(_) = open(context, "open.go", dynamic.nil())
  heard(seen) |> should.equal(#("open control", Ok("ran")))
  heard(seen) |> should.equal(#("open state", Ok("ran")))
  heard(seen) |> should.equal(#("open providers", Ok("some")))
  let assert Ok(#(_, closed)) =
    find_route(composition.routes(composed), "closed")
  let assert Ok(_) = closed(context, "closed.go", dynamic.nil())
  heard(seen)
  |> should.equal(#(
    "closed control",
    Error("closed does not declare session_control"),
  ))
  heard(seen)
  |> should.equal(#(
    "closed state",
    Error("closed does not declare session_state"),
  ))
  // A list has no failing path, so a denied provider list is empty.
  heard(seen) |> should.equal(#("closed providers", Ok("none")))

  let daemon = daemon(ledger)
  let request = request.new() |> request.set_method(http.Post)
  let assert Ok(service) = extension.service(installed, "open")
  service.handle(daemon, [], request |> request.set_body(<<>>), live())
  heard(seen) |> should.equal(#("open upstream", Error("host upstream")))
  let assert Ok(service) = extension.service(installed, "closed")
  service.handle(daemon, [], request |> request.set_body(<<>>), live())
  heard(seen)
  |> should.equal(#(
    "closed upstream",
    Error("closed does not declare upstream"),
  ))

  composition.close(composed)
  store.close(ledger)
}

fn follower() -> fn(sqlight.Connection, follow.Change) -> Result(Nil, String) {
  fn(_, _) { Ok(Nil) }
}

fn find_route(
  routes: List(host.Route),
  name: String,
) -> Result(host.Route, Nil) {
  list.find(routes, fn(route) { route.0 == name })
}

/// A daemon whose capabilities all answer, so a refusal comes from the gate.
fn daemon(ledger: store.Store) -> extension.Daemon {
  extension.Daemon(
    "/tmp",
    inbox.extension_inbox(),
    fn(_, _, _) { Error("host upstream") },
    fn(_, _) { [] },
    fn() { fn(_, _) { [] } },
    fn() { [] },
    fn() { Ok([]) },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_, _) { "" },
    fn(_) { command.Context(fn(_) { Ok(json.null()) }, "s") },
    fn(_) { Ok(session_control.RunningState(True)) },
    fn() { Error(Nil) },
    jobs.capability("/tmp"),
    locations.capability(),
    worktree.origins(),
    fn(_) { dict.from_list([#("s", ["linked"])]) },
    extension.unscoped(ledger),
  )
}

/// The live request a buffered service is also handed. The fixture service
/// never reads it, and a test cannot open a mist connection.
fn live() -> request.Request(mist.Connection) {
  request.new() |> request.set_body(coerce(Nil))
}

/// The constructors `command.StateOp` declares, read from its source: each
/// line of the type's body that starts with a capital letter.
fn declared_operations() -> List(String) {
  let assert Ok(source) =
    read_file("../../packages/albedo_sdk/src/albedo_sdk/command.gleam")
  let assert Ok(source) = bit_array.to_string(source)
  let assert Ok(#(_, body)) = string.split_once(source, "pub type StateOp {\n")
  let assert Ok(#(body, _)) = string.split_once(body, "\n}\n")
  string.split(body, "\n")
  |> list.filter_map(fn(line) {
    let line = string.trim_start(line)
    case string.first(line) {
      Ok(first) ->
        case
          string.uppercase(first) == first && string.lowercase(first) != first
        {
          True ->
            string.split(line, "(")
            |> list.first
            |> result.map(string.trim)
          False -> Error(Nil)
        }
      Error(Nil) -> Error(Nil)
    }
  })
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, dynamic.Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "tuple_to_list")
fn record_values(record: a) -> List(dynamic.Dynamic)

/// The host gate denies exactly the fields `capability.fields` lists for
/// each context, which the lint rule also reads, so the gate, the table,
/// and the lint cannot disagree. Each context's field names are listed in
/// declaration order; a new field fails here until it is classified. The
/// one other field the gate changes is `Daemon.session_state`, which keeps
/// the session rule for the operations `capability.session_functions`
/// lists unless the extension declares every capability they need.
pub fn the_gate_denies_exactly_the_fields_the_table_lists_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let scope = extension.unscoped(ledger)
  let every =
    list.flatten([
      capability.fields,
      capability.functions,
      capability.session_functions,
    ])
    |> list.map(fn(entry) { entry.2 })
    |> list.unique
  let host_context =
    host.Context(
      inbox.extension_inbox(),
      mail.letters(),
      "s",
      "/tmp",
      [coerce(1)],
      worktree.capability([], [follower()]),
      [coerce(3)],
      fn(_) { Nil },
      fn(_, _, _) { Error("shell") },
      fn(_, _, _) { Error("mail") },
      fn(_, _, _) { Ok(None) },
      fn(_, _) { Ok(None) },
      command.Context(fn(_) { Ok(json.null()) }, "s"),
      fn(_) { Ok(session_control.RunningState(True)) },
      resources.capability(),
      worktree.origins(),
      scope,
    )
  let daemon = daemon(ledger)
  let preparation =
    extension.Preparation(
      extension.preparation_owner(process.self()),
      mail.letters(),
      "s",
      "/tmp",
      fn() { Ok(None) },
      fn() { Ok(1) },
      fn() { Ok(capabilities.unscoped()) },
      fn() { Ok("/tmp") },
      fn(_) { Ok(#("", [])) },
      locations.capability(),
      worktree.capability([], []),
      worktree.origins(),
      scope,
    )
  let startup =
    extension.Startup(
      inbox.extension_inbox(),
      fn(_, _, _) { Nil },
      selection.capability([], []),
      scope,
    )
  let setup = extension.Setup(inbox.extension_inbox(), scope)
  let bindings =
    transfer.BindingsContext(["s"], fn(_) { option.Some("url") }, scope)
  let activation = transfer.Activation(["s"], inbox.extension_inbox(), scope)
  let invocation =
    command.Invocation(
      fn(_) { Ok(json.null()) },
      "s",
      scope,
      selection.capability([], []),
    )
  let contexts = [
    #(
      "host.Context",
      [
        "inbox", "letters", "session", "workspace", "searches", "worktrees",
        "imagegens", "progress", "read_shell_output", "send_mail", "ask_moved",
        "correspondents", "session_state", "control", "kernel_resources",
        "origins", "storage",
      ],
      record_values(host_context),
      fn(fixture) { record_values(extension.gate_host(host_context, fixture)) },
    ),
    #(
      "extension.Daemon",
      [
        "home", "inbox", "upstream", "models", "efforts", "sessions", "searches",
        "invalidate", "tell_refused", "hook_gone", "session_state", "control",
        "intake_port", "kernel_jobs", "hosts", "origins", "linked_summaries",
        "storage",
      ],
      record_values(daemon),
      fn(fixture) { record_values(extension.gate_daemon(daemon, fixture)) },
    ),
    #(
      "extension.Preparation",
      [
        "owner", "letters", "session", "workspace", "editor_overlay",
        "intake_port", "preferences", "project_files", "instructions", "hosts",
        "worktrees", "origins", "storage",
      ],
      record_values(preparation),
      fn(fixture) {
        record_values(extension.gate_preparation(preparation, fixture))
      },
    ),
    #(
      "extension.Startup",
      ["inbox", "invalidate", "selection", "storage"],
      record_values(startup),
      fn(fixture) { record_values(extension.gate_startup(startup, fixture)) },
    ),
    #(
      "extension.Setup",
      ["inbox", "storage"],
      record_values(setup),
      fn(fixture) { record_values(extension.gate_setup(setup, fixture)) },
    ),
    #(
      "transfer.BindingsContext",
      ["sessions", "intake_url", "storage"],
      record_values(bindings),
      fn(fixture) { record_values(extension.gate_bindings(bindings, fixture)) },
    ),
    #(
      "transfer.Activation",
      ["sessions", "inbox", "storage"],
      record_values(activation),
      fn(fixture) {
        record_values(extension.gate_activation(activation, fixture))
      },
    ),
    #(
      "command.Invocation",
      ["state", "session", "storage", "selection"],
      record_values(invocation),
      fn(fixture) {
        record_values(extension.gate_invocation(invocation, fixture))
      },
    ),
  ]
  list.each(contexts, fn(entry) {
    let #(context, names, original, gated) = entry
    let assert [_tag, ..values] = original
    list.length(values) |> should.equal(list.length(names))
    let changed = fn(uses) {
      let assert [_tag, ..after] = gated(fixture(uses))
      list.zip(names, list.zip(values, after))
      |> list.filter_map(fn(field) {
        case field.1.0 == field.1.1 {
          True -> Error(Nil)
          False -> Ok(field.0)
        }
      })
    }
    // Declaring everything changes nothing.
    #(context, changed(every)) |> should.equal(#(context, []))
    list.each(every, fn(wanted) {
      let ruled = case
        context == "extension.Daemon"
        && list.contains(capability.state_operations(), wanted)
      {
        True -> ["session_state"]
        False -> []
      }
      let expected =
        list.filter_map(capability.fields, fn(field) {
          case field.0 == context && field.2 == wanted {
            True -> Ok(field.1)
            False -> Error(Nil)
          }
        })
        |> list.append(ruled)
      let denied = changed(list.filter(every, fn(other) { other != wanted }))
      #(context, capability.name(wanted), list.sort(denied, string.compare))
      |> should.equal(#(
        context,
        capability.name(wanted),
        list.sort(expected, string.compare),
      ))
    })
  })
  store.close(ledger)
}

fn fixture(uses: List(capability.Capability)) -> extension.Extension {
  extension.Extension(
    "fixture",
    "fixture",
    [],
    [],
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

/// The SDK functions `capability.functions` lists check the handle the host
/// built for the calling extension, so holding a handle does not let an
/// extension that does not declare their capability list sessions or change
/// another session's family row. A host handle may call them all.
pub fn capability_functions_refuse_a_handle_whose_extension_does_not_declare_them_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let silent = extension.storage_of(fixture([]), ledger)
  let declaring =
    extension.storage_of(
      fixture([capability.Sessions, capability.SessionControl]),
      ledger,
    )
  let sessions = "fixture does not declare sessions"
  let control = "fixture does not declare session_control"
  history.sessions(silent, "", False, False) |> should.equal(Error(sessions))
  family.children(silent, "s") |> should.equal(Error(sessions))
  family.set_role(silent, "s", "lead") |> should.equal(Error(control))
  family.set_verifier(silent, "s", "true") |> should.equal(Error(control))
  history.sessions(declaring, "", False, False) |> should.equal(Ok([]))
  family.children(declaring, "s") |> should.equal(Ok([]))
  family.set_role(declaring, "s", "lead") |> should.equal(Ok(Nil))
  family.set_verifier(declaring, "s", "true") |> should.equal(Ok(Nil))
  history.sessions(storage.host(ledger), "", False, False)
  |> should.equal(Ok([]))
  store.close(ledger)
}

/// Every recorded kernel is keyed by its session's ID, so the listing the
/// `kernel_resources` capability reads is gated under `Sessions` like any
/// other listing of sessions, for the handle the extension passes it.
pub fn recorded_kernels_refuse_a_handle_without_sessions_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let recorded = resources.capability().recorded
  recorded(extension.storage_of(fixture([]), ledger))
  |> should.equal(Error("fixture does not declare sessions"))
  recorded(extension.storage_of(fixture([capability.Sessions]), ledger))
  |> should.equal(Ok(dict.new()))
  store.close(ledger)
}

fn session(ledger: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        id,
        "/work",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
      ),
    )
  Nil
}

/// Turning a family name into a session ID, reading a child's parent or a
/// peer's initiator, and reading the session a worktree records each answer
/// another session's ID, so each is gated under `Sessions`. Reads that
/// answer only the named session's own data stay plain for any handle.
pub fn session_id_lookups_refuse_a_handle_without_sessions_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  session(ledger, "p")
  session(ledger, "c")
  let assert Ok(_) =
    store.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,?,?,1,0)",
      [sqlight.text("c"), sqlight.text("p"), sqlight.text("scout")],
    )
  let silent = extension.storage_of(fixture([]), ledger)
  let declaring = extension.storage_of(fixture([capability.Sessions]), ledger)
  let refusal = "fixture does not declare sessions"
  let nobody = fn(_, _) { Ok(None) }
  let scout = identity.Address("c", "scout")

  family.resolve(silent, "p", "scout") |> should.equal(Error(refusal))
  family.locate(silent, "p", "scout", nobody) |> should.equal(Error(refusal))
  family.remote(silent, "p", "scout", nobody) |> should.equal(Error(refusal))
  family.get(silent, "c") |> should.equal(Error(refusal))
  family.started_by(silent, "c") |> should.equal(Error(refusal))
  worktree.list(silent, [], "/work", None, True)
  |> should.equal(Error(refusal))
  worktree.get(silent, [], "/work", "one") |> should.equal(Error(refusal))

  family.resolve(declaring, "p", "scout") |> should.equal(Ok(scout))
  family.locate(declaring, "p", "scout", nobody)
  |> should.equal(Ok(identity.Here(scout)))
  family.remote(declaring, "p", "scout", nobody) |> should.equal(Ok(None))
  family.get(declaring, "c")
  |> should.equal(Ok(Some(identity.Member("c", "p", "scout", 1, False))))
  family.started_by(declaring, "c") |> should.equal(Ok(None))
  worktree.list(declaring, [], "/work", None, True) |> should.equal(Ok([]))
  worktree.get(declaring, [], "/work", "one")
  |> should.equal(Error("worktree not found: one"))

  // What a caller asks about the session it names stays plain.
  family.owns(silent, "p", "c") |> should.be_true
  family.closed(silent, "c") |> should.equal(Ok(False))
  family.name_of(silent, "c") |> should.equal("scout")
  store.close(ledger)
}

/// The typed reads that replaced extension SQL on core tables keep the
/// rules of the gated readers: finding a session by name, listing every
/// session, or asking whether any works in a workspace needs `Sessions`,
/// another session's workspace needs `Sessions`, its transcript and context
/// use need `History`, the letters an extension posted need `Inbox`, and
/// whom a session asked for work needs `Mail` and `Sessions`. What a caller
/// asks about the sessions it names stays plain.
pub fn typed_core_reads_keep_the_capability_rules_test() -> Nil {
  let ledger = history_ledger()
  let assert Ok(_) = mail.initialise(ledger)
  let assert Ok(_) = moves.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let bound = fn(uses) {
    extension.session_storage_of(fixture(uses), ledger, "own")
  }
  let silent = bound([])

  // Discovery.
  sessions.find(silent, "other") |> should.equal(denied("sessions"))
  sessions.all(silent) |> should.equal(denied("sessions"))
  sessions.occupied(silent, "/work") |> should.equal(denied("sessions"))
  let assert Ok(Some(found)) =
    sessions.find(bound([capability.Sessions]), "other")
  found.names.id |> should.equal("other")
  sessions.all(bound([capability.Sessions]))
  |> result.map(list.length)
  |> should.equal(Ok(2))
  sessions.occupied(bound([capability.Sessions]), "/work")
  |> should.equal(Ok(True))

  // A workspace: the bound session's freely, another's under `Sessions`.
  sessions.describe(silent, ["own"])
  |> result.map(list.map(_, fn(summary) { summary.workspace }))
  |> should.equal(Ok(["/work"]))
  sessions.describe(silent, ["own", "other"])
  |> should.equal(denied("sessions"))
  sessions.describe(bound([capability.Sessions]), ["other"])
  |> result.map(list.length)
  |> should.equal(Ok(1))

  // Transcript rows and context use: another session's under `History`.
  let assert Ok([_, ..]) = history.seqs(silent, "own", 0, 10)
  history.seqs(silent, "other", 0, 10) |> should.equal(denied("history"))
  history.spans(silent, "other", [#(0, 1_000_000)])
  |> should.equal(denied("history"))
  history.context_use(silent, "other") |> should.equal(denied("history"))
  let assert Ok([Some(_)]) =
    history.spans(bound([capability.History]), "other", [#(0, 1_000_000)])
  history.context_use(bound([capability.History]), "other")
  |> should.equal(Ok(Some(session_info.ContextUse(False, None))))

  // Letters.
  let posted = fn(handle) {
    storage.query(handle, fn(connection) {
      sdk_mail.statuses_in(handle, connection, ["letter"])
      |> result.try(fn(_) { sdk_mail.queued_in(handle, connection, ["own"]) })
    })
  }
  posted(silent) |> should.equal(denied("inbox"))
  posted(bound([capability.Inbox])) |> should.equal(Ok([]))
  sdk_mail.requested(bound([capability.Sessions]), "own")
  |> should.equal(denied("mail"))
  sdk_mail.requested(bound([capability.Mail]), "own")
  |> should.equal(denied("sessions"))
  sdk_mail.requested(bound([capability.Mail, capability.Sessions]), "own")
  |> should.equal(Ok([]))

  // Plain facts about the sessions a caller names.
  let unbound = extension.storage_of(fixture([]), ledger)
  sessions.names(unbound, ["other"])
  |> result.map(list.map(_, fn(names) { names.id }))
  |> should.equal(Ok(["other"]))
  sessions.standing(unbound, "other")
  |> should.equal(Ok(Some(session_info.Standing(False, False))))
  sessions.importing(unbound, ["own", "other"]) |> should.equal(Ok(set.new()))
  store.close(ledger)
}

/// Each `capability.session_functions` read of `session` through `handle`,
/// by name, with what it answered: the value it read, inspected, or the
/// error.
fn history_reads(
  handle: storage.Storage,
  session: String,
) -> List(#(String, Result(String, String))) {
  let read = fn(outcome: Result(a, String)) {
    result.map(outcome, string.inspect)
  }
  // A snapshot that names the session, past every row it holds.
  let forged = transcript.Snapshot(session, 1_000_000, 0)
  [
    #("history.get", read(history.get(handle, session))),
    #("history.acp_marker", read(history.acp_marker(handle, session))),
    #("history.snapshot", read(history.snapshot(handle, session))),
    #(
      "history.source_stats",
      read(history.source_stats(handle, forged, forged.upper)),
    ),
    #(
      "history.latest_user_seq",
      read(history.latest_user_seq(handle, forged, 1)),
    ),
    #(
      "history.rows_before",
      read(history.rows_before(handle, forged, 1_000_000)),
    ),
    #(
      "history.fold_sources",
      read(
        history.fold_sources(handle, forged, 0, 1_000_000, [], fn(acc, row) {
          transcript.Continue([tool.row_text(row.entry.input), ..acc])
        }),
      ),
    ),
    #(
      "history.uploaded_image",
      read(history.uploaded_image(handle, session, None, 0, 0)),
    ),
    #(
      "tool.transcript_read",
      read(tool.transcript_read(handle, session, 0, None, 0, 4000)),
    ),
    #(
      "tool.source_page",
      read(tool.source_page(handle, forged, 0, 1_000_000, "row", 0, 4000)),
    ),
    #("search.newest", read(search.newest(handle, session, "needle", 3))),
    #(
      "search.page",
      read(search.page(handle, session, "needle", 0, 1_000_000, 0, 10)),
    ),
    #(
      "search.transcript_grep",
      read(search.transcript_grep(
        handle,
        session,
        "needle",
        5,
        0,
        None,
        None,
        False,
      )),
    ),
    #("search.running_call", read(search.running_call(handle, session))),
    #("request_history.last_turn", read(requests.last_turn(handle, session))),
    #("journal.recent", read(journal.recent(handle, session, 5))),
    #("journal.unfinished", read(journal.unfinished(handle, session))),
    #("journal.get", read(journal.get(handle, session <> "/cell"))),
    #(
      "journal.saved_trace",
      journal.saved_trace(handle, session <> "/cell")
        |> option.to_result("no trace")
        |> read,
    ),
  ]
}

/// What `history_reads` answers when the gate refuses `extension` every
/// read: the refusal for each, and no trace.
fn refused_reads(
  reads: List(#(String, Result(String, String))),
  extension: String,
) -> List(#(String, Result(String, String))) {
  list.map(reads, fn(read) {
    case read.0 {
      "journal.saved_trace" -> #(read.0, Error("no trace"))
      name -> #(name, Error(extension <> " does not declare history"))
    }
  })
}

/// Two sessions, `own` and `other`, each with a user message naming it, an
/// uploaded image, a successful turn, and a started kernel cell with a
/// trace.
fn history_ledger() -> store.Store {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let host = storage.host(ledger)
  let assert Ok(_) = journal.initialise(host)
  list.each(["own", "other"], fn(id) {
    session(ledger, id)
    // Each session uploads different bytes.
    let data = case id {
      "own" -> "aGVsbG8="
      _ -> "d29ybGQ="
    }
    let assert Ok(image) = types.image("image/png", data, 1, 1, 5)
    let assert Ok(_) =
      conversation.commit(
        ledger,
        id,
        [
          types.User("needle in " <> id),
          types.UserImage("a picture from " <> id, [image]),
        ],
        session_info.Idle,
      )
    let assert Ok(_) =
      store.write(
        ledger,
        "INSERT INTO provider_requests(session,seq,kind,profile,provider,model,started_ms,finished_ms,outcome,head_hash,inputs) VALUES(?,2,'turn','p','p','m',0,0,'ok',?,2)",
        [sqlight.text(id), sqlight.text("head-" <> id)],
      )
    let cell = id <> "/cell"
    let assert Ok(_) =
      store.write(
        ledger,
        "INSERT INTO cells(id,session,source,status,started) VALUES(?,?,?,'saved',1)",
        [
          sqlight.text(cell),
          sqlight.text(id),
          sqlight.text("print('" <> id <> "')"),
        ],
      )
    let assert Ok(_) =
      journal.settle(
        host,
        cell,
        Error(kernel.Detached),
        [
          #(
            cell,
            dynamic.properties([
              #(
                dynamic.string("activities"),
                dynamic.list([dynamic.string("ran in " <> id)]),
              ),
              #(dynamic.string("changes"), dynamic.list([])),
            ]),
          ),
        ],
        None,
      )
    Nil
  })
  ledger
}

/// A handle the host binds to a session reads that session's stored
/// history without a capability, and answers exactly what a host handle
/// does, but another session's only when its extension declares
/// `History`. An unbound handle, such as a service's, reads none without
/// it. A host handle reads any session.
pub fn history_reads_of_another_session_need_history_test() -> Nil {
  let ledger = history_ledger()
  let host = storage.host(ledger)
  let bound = extension.session_storage_of(fixture([]), ledger, "own")
  let declaring =
    extension.session_storage_of(fixture([capability.History]), ledger, "own")
  let unbound = extension.storage_of(fixture([]), ledger)
  let own = history_reads(host, "own")
  let other = history_reads(host, "other")

  // The seeded data answers every read, and each session's differs, so
  // the comparisons below say which session a read reached.
  list.filter(list.append(own, other), fn(read) { result.is_error(read.1) })
  |> should.equal([])
  list.filter(list.zip(own, other), fn(pair) { pair.0 == pair.1 })
  |> list.map(fn(pair) { pair.0.0 })
  |> should.equal(["history.acp_marker", "search.running_call"])
  history_reads(bound, "own") |> should.equal(own)
  history_reads(declaring, "own") |> should.equal(own)
  history_reads(declaring, "other") |> should.equal(other)
  history_reads(bound, "other") |> should.equal(refused_reads(other, "fixture"))
  history_reads(unbound, "own") |> should.equal(refused_reads(own, "fixture"))
  store.close(ledger)
}

/// `history_ledger` with letters in each session's inbox, from the other
/// session: a request it delivered, filed under `group-<session>`, a letter
/// still waiting filed there, and a waiting letter filed under nothing.
fn mail_ledger() -> store.Store {
  let ledger = history_ledger()
  let assert Ok(_) = mail.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  list.each([#("own", "other"), #("other", "own")], fn(pair) {
    let #(id, peer) = pair
    let post = fn(kind, key) {
      let assert Ok(True) =
        mail.post_input(
          ledger,
          input.Input(
            ..input.note(id, peer, "for " <> id, "for " <> id),
            from: input.Agent(peer, peer),
            kind:,
            key:,
          ),
        )
      Nil
    }
    post(letter.RequestLetter, input.Filed(id <> "-asked", "group-" <> id))
    post(letter.Message, input.Filed(id <> "-waiting", "group-" <> id))
    post(letter.Message, input.Once(id <> "-loose"))
    // Delivered after every letter the session sent back, so it owes a
    // reply.
    let assert Ok(_) =
      store.write(ledger, "UPDATE mail SET delivered_at=? WHERE id=?", [
        sqlight.int(9_999_999_999_999),
        sqlight.text(id <> "-asked"),
      ])
    Nil
  })
  ledger
}

/// Each `sdk/mail` read of `session`'s letters through `handle`, and each
/// read of the `input.Inbox` and `mail.Letters` the host hands extensions,
/// by name, with what it answered.
fn mail_reads(
  handle: storage.Storage,
  session: String,
) -> List(#(String, Result(String, String))) {
  let read = fn(outcome: Result(a, String)) {
    result.map(outcome, string.inspect)
  }
  let sorted = fn(outcome) {
    result.map(
      outcome,
      list.sort(_, fn(a: sdk_mail.Status, b) { string.compare(a.id, b.id) }),
    )
  }
  let group = "group-" <> session
  storage.query(handle, fn(connection) {
    [
      #(
        "mail.statuses_in",
        read(sdk_mail.statuses_in(handle, connection, [session <> "-asked"])),
      ),
      #(
        "mail.queued_in",
        read(sorted(sdk_mail.queued_in(handle, connection, [session]))),
      ),
      #(
        "mail.undelivered_in",
        read(sdk_mail.undelivered_in(handle, connection, group, "", 10)),
      ),
      #(
        "mail.delivered_in",
        read(sdk_mail.delivered_in(handle, connection, group, "", 10)),
      ),
      #("mail.requested", read(sdk_mail.requested(handle, session))),
      #(
        "inbox.waiting",
        read(
          inbox.extension_inbox().waiting(handle, session, [
            session <> "-loose",
            session <> "-waiting",
          ])
          |> result.map(list.sort(_, string.compare)),
        ),
      ),
      #(
        "letters.owed_requesters",
        read(mail.letters().owed_requesters(handle, session)),
      ),
      #(
        "letters.open_json",
        read(
          mail.letters().open_json(handle, session)
          |> result.map(json.to_string),
        ),
      ),
    ]
  })
}

/// Files `session`'s loose letter under its group through `handle`, and
/// answers how many letters the group holds undelivered afterwards, as the
/// host reads them.
fn file_loose(
  ledger: store.Store,
  handle: storage.Storage,
  session: String,
) -> #(Result(Nil, String), Int) {
  let group = "group-" <> session
  let filed =
    storage.query(handle, fn(connection) {
      sdk_mail.file_in(handle, connection, group, [session <> "-loose"])
    })
  let host = storage.host(ledger)
  let assert Ok(page) =
    storage.query(host, fn(connection) {
      sdk_mail.undelivered_in(host, connection, group, "", 10)
    })
  #(filed, list.length(page))
}

/// The `sdk/mail` reads of a session's letters, and the inbox and letter
/// reads the host hands extensions, keep the session rule: a handle bound to
/// a session reads, files, and withdraws that session's letters with the
/// capabilities the reads need, and answers what a host handle does, but
/// another session's only when its extension declares `Correspondence`.
/// An unbound handle, such as a service's, reaches none without it. A host
/// handle reaches every session's. `History` grants no letters, and
/// `Correspondence` no transcript.
pub fn mail_reads_of_another_session_need_correspondence_test() -> Nil {
  let ledger = mail_ledger()
  let needs = [capability.Inbox, capability.Mail, capability.Sessions]
  let host = storage.host(ledger)
  let bound = extension.session_storage_of(fixture(needs), ledger, "own")
  let declaring =
    extension.session_storage_of(
      fixture([capability.Correspondence, ..needs]),
      ledger,
      "own",
    )
  let historian =
    extension.session_storage_of(
      fixture([capability.History, ..needs]),
      ledger,
      "own",
    )
  let unbound = extension.storage_of(fixture(needs), ledger)
  let own = mail_reads(host, "own")
  let other = mail_reads(host, "other")
  let refused = fn(reads: List(#(String, Result(String, String)))) {
    list.map(reads, fn(read) { #(read.0, denied("correspondence")) })
  }

  // The seeded letters answer every read, and each session's differ, so
  // the comparisons below say whose letters a read reached.
  list.filter(list.append(own, other), fn(read) { result.is_error(read.1) })
  |> should.equal([])
  list.filter(list.zip(own, other), fn(pair) { pair.0 == pair.1 })
  |> should.equal([])
  list.filter(own, fn(read) { read.1 == Ok("[]") }) |> should.equal([])
  mail_reads(bound, "own") |> should.equal(own)
  mail_reads(declaring, "own") |> should.equal(own)
  mail_reads(declaring, "other") |> should.equal(other)
  mail_reads(bound, "other") |> should.equal(refused(other))
  mail_reads(unbound, "own") |> should.equal(refused(own))
  mail_reads(historian, "other") |> should.equal(refused(other))
  // Nor does the capability for letters read another session's transcript.
  history.get(declaring, "other") |> should.equal(denied("history"))

  // Letter IDs that name another session's letter are refused with it.
  storage.query(bound, fn(connection) {
    sdk_mail.statuses_in(bound, connection, ["own-asked", "other-asked"])
  })
  |> should.equal(denied("correspondence"))

  // Filing: a refused call files nothing.
  file_loose(ledger, bound, "other")
  |> should.equal(#(denied("correspondence"), 1))
  file_loose(ledger, unbound, "own")
  |> should.equal(#(denied("correspondence"), 1))
  file_loose(ledger, bound, "own") |> should.equal(#(Ok(Nil), 2))
  file_loose(ledger, declaring, "other") |> should.equal(#(Ok(Nil), 2))

  // Whether a child owes its parent a reply reads both their letters.
  let owes = fn(handle) { mail.letters().owes_reply(handle, "own", "other") }
  owes(host) |> should.equal(Ok(True))
  owes(declaring) |> should.equal(Ok(True))
  owes(bound) |> should.equal(denied("correspondence"))

  // Withdrawing: a refused call leaves the letter waiting.
  let withdraw = fn(handle, session) {
    let withdrawn =
      inbox.extension_inbox().withdraw(handle, session, session <> "-loose")
    let assert Ok(left) =
      inbox.extension_inbox().waiting(host, session, [session <> "-loose"])
    #(withdrawn, left)
  }
  withdraw(bound, "other")
  |> should.equal(#(denied("correspondence"), ["other-loose"]))
  withdraw(unbound, "own")
  |> should.equal(#(denied("correspondence"), ["own-loose"]))
  withdraw(bound, "own") |> should.equal(#(Ok(True), []))
  withdraw(declaring, "other") |> should.equal(#(Ok(True), []))
  store.close(ledger)
}

/// A service reaches any session's actor through `Daemon.session_state`,
/// but its handle is bound to none, so the operations that read or drop a
/// session's queue of letters need `Correspondence`, and those that read
/// its context, kernel, or jobs need `History`, as the SDK reads do.
/// `SessionState` alone still sets and reports a session's settings and
/// stops its jobs.
pub fn session_state_keeps_the_session_rule_test() -> Nil {
  let ledger = mail_ledger()
  let host = storage.host(ledger)
  // A session's actor, standing in for the daemon's: it answers each
  // operation from the seeded ledger, as the host reads it.
  let actor = fn(session) {
    command.Context(
      fn(op) {
        case op {
          command.QueueRead(..) ->
            storage.query(host, fn(connection) {
              sdk_mail.queued_in(host, connection, [session])
            })
            |> result.map_error(command.Other)
            |> result.map(fn(letters) {
              list.map(letters, fn(letter) { letter.id })
              |> list.sort(string.compare)
              |> json.array(json.string)
            })
          command.QueueDrop(ids) ->
            list.try_map(ids, fn(id) { mail.withdraw(ledger, session, id) })
            |> result.map_error(command.Other)
            |> result.map(json.array(_, json.bool))
          command.ContextPage(..) ->
            history.get(host, session)
            |> result.map_error(command.Other)
            |> result.map(fn(info) { json.string(string.inspect(info)) })
          // The output of the session's kernel cell, from its journal.
          command.KernelRead(read) ->
            journal.recent(host, session, 5)
            |> result.map_error(command.Other)
            |> result.map(string.inspect)
            |> result.try(fn(output) {
              read(None) |> result.replace(json.string(output))
            })
          command.KernelStopJob(..) -> Ok(json.string("stopped"))
          _ -> Ok(json.string("model"))
        }
      },
      session,
    )
  }
  let state = fn(uses, op) {
    let extension = fixture([capability.SessionState, ..uses])
    let gated =
      extension.gate_daemon(
        extension.Daemon(
          ..daemon(ledger),
          session_state: actor,
          storage: extension.storage_of(extension, ledger),
        ),
        extension,
      )
    gated.session_state("other").state(op)
    |> result.map_error(command.state_error_text)
    |> result.map(json.to_string)
  }
  let read = command.QueueRead(10, fn(_, _) { json.null() })
  let drop = command.QueueDrop(["other-loose"])
  let page = command.ContextPage("history", 0)
  let left = fn() {
    let assert Ok(left) =
      inbox.extension_inbox().waiting(host, "other", ["other-loose"])
    left
  }
  let assert Ok(queued) = actor("other").state(read)
  let queued = json.to_string(queued)
  let assert Ok(context) = actor("other").state(page)
  let context = json.to_string(context)
  // The seeded queue and context are there to read.
  queued |> should.equal("[\"other-loose\",\"other-waiting\"]")

  state([], read) |> should.equal(denied("correspondence"))
  state([capability.History], read) |> should.equal(denied("correspondence"))
  state([capability.Correspondence], read) |> should.equal(Ok(queued))
  state([], page) |> should.equal(denied("history"))
  state([capability.Correspondence], page) |> should.equal(denied("history"))
  state([capability.History], page) |> should.equal(Ok(context))
  state([], command.ModelGet) |> should.equal(Ok("\"model\""))

  // The kernel's output is the session's history; stopping a job is not.
  let kernel = command.KernelRead(fn(_) { Ok(json.null()) })
  let assert Ok(output) = actor("other").state(kernel)
  let output = json.to_string(output)
  string.contains(output, "other/cell") |> should.be_true
  state([], kernel) |> should.equal(denied("history"))
  state([capability.Correspondence], kernel) |> should.equal(denied("history"))
  state([capability.History], kernel) |> should.equal(Ok(output))
  state([], command.KernelJobs(fn(_, _) { json.null() }))
  |> should.equal(denied("history"))
  state([], command.KernelStopJob("job")) |> should.equal(Ok("\"stopped\""))

  // A refused drop leaves the letter waiting.
  state([capability.History], drop) |> should.equal(denied("correspondence"))
  left() |> should.equal(["other-loose"])
  state([capability.Correspondence], drop) |> should.equal(Ok("[true]"))
  left() |> should.equal([])
  store.close(ledger)
}

/// One of each `command.StateOp`. The `case` in `sample_index` has no
/// catch-all, so a new operation fails to compile there until it is
/// classified, and `every_state_operation_is_classified_test` checks this
/// list against the constructors `sdk/command` declares, so it cannot fall
/// behind either.
fn every_operation() -> List(command.StateOp) {
  [
    command.ModelGet,
    command.ModelSelect("m", None, None),
    command.EffortGet,
    command.EffortSelect("high"),
    command.CompactAtGet,
    command.CompactAtSet(None),
    command.NameGet,
    command.NameSelect(None),
    command.NameSuggest("n"),
    command.ContextSummary,
    command.Compact(None),
    command.ContextPage("history", 0),
    command.Submit("d", "t", "c"),
    command.Refresh,
    command.ReloadCatalogs,
    command.QueueRead(1, fn(_, _) { json.null() }),
    command.QueueDrop([]),
    command.QueueArrange([]),
    command.QuietTurn,
    command.KernelReport,
    command.KernelUpgrade,
    command.KernelRestart,
    command.KernelRestartOf("s", command.UserCall),
    command.KernelJobs(fn(_, _) { json.null() }),
    command.KernelStopJob("j"),
    command.Accounts,
    command.KernelRead(fn(_) { Ok(json.null()) }),
    command.ExtensionChanged("/extensions/example"),
    command.Shake([]),
  ]
}

fn sample_index(op: command.StateOp) -> Int {
  case op {
    command.ModelGet -> 0
    command.ModelSelect(..) -> 1
    command.EffortGet -> 2
    command.EffortSelect(..) -> 3
    command.CompactAtGet -> 4
    command.CompactAtSet(..) -> 5
    command.NameGet -> 6
    command.NameSelect(..) -> 7
    command.NameSuggest(..) -> 8
    command.ContextSummary -> 9
    command.Compact(..) -> 10
    command.ContextPage(..) -> 11
    command.Submit(..) -> 12
    command.Refresh -> 13
    command.ReloadCatalogs -> 14
    command.QueueRead(..) -> 15
    command.QueueDrop(..) -> 16
    command.QueueArrange(..) -> 17
    command.QuietTurn -> 18
    command.KernelReport -> 19
    command.KernelUpgrade -> 20
    command.KernelRestart -> 21
    command.KernelRestartOf(..) -> 22
    command.KernelJobs(..) -> 23
    command.KernelStopJob(..) -> 24
    command.Accounts -> 25
    command.KernelRead(..) -> 26
    command.ExtensionChanged(..) -> 27
    command.Shake(..) -> 28
  }
}

/// `command.other_session_needs` decides every operation, and
/// `capability.session_functions`, which the lint reads, lists exactly the
/// operations it gives a capability, with that capability. The gate refuses
/// an operation whose two answers disagree.
pub fn every_state_operation_is_classified_test() -> Nil {
  let operations = every_operation()
  list.map(operations, sample_index)
  |> should.equal(list.index_map(operations, fn(_, index) { index }))
  // One sample of every constructor `StateOp` declares, each once.
  list.map(operations, command.operation_name)
  |> list.sort(string.compare)
  |> should.equal(list.sort(declared_operations(), string.compare))
  list.each(operations, fn(op) {
    let name = command.operation_name(op)
    #(
      name,
      capability.of_session_function("albedo_sdk/command", name)
        |> option.from_result,
    )
    |> should.equal(#(name, command.other_session_needs(op)))
  })
  let names = list.map(operations, command.operation_name)
  list.filter(capability.session_functions, fn(entry) {
    entry.0 == "albedo_sdk/command" && !list.contains(names, entry.1)
  })
  |> should.equal([])
}

/// Searching every session's messages both lists other sessions and reads
/// their transcripts, so it needs `Sessions` and `History`.
pub fn searching_every_session_needs_sessions_and_history_test() -> Nil {
  let ledger = history_ledger()
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let find = fn(handle) {
    agent_sessions.find(handle, "own", "needle", "", False, False, 0, 100)
    |> result.map(
      list.map(_, fn(found: agent_sessions.Found) { found.info.id }),
    )
  }
  let bound = fn(uses) {
    extension.session_storage_of(fixture(uses), ledger, "own")
  }
  // The other session's message matches, so the search reads its text.
  find(storage.host(ledger)) |> should.equal(Ok(["other"]))
  find(bound([capability.History, capability.Sessions]))
  |> should.equal(Ok(["other"]))
  find(bound([capability.Sessions]))
  |> should.equal(Error("fixture does not declare history"))
  find(bound([capability.History]))
  |> should.equal(Error("fixture does not declare sessions"))
  store.close(ledger)
}

/// The host binds the handle a route receives to the calling session and
/// leaves a service's handle unbound, so a route reads its own session
/// without a capability and a service reads none.
pub fn the_host_binds_a_routes_handle_to_its_session_test() -> Nil {
  let ledger = history_ledger()
  let seen = process.new_subject()
  let read = fn(handle, stage, session) {
    process.send(
      seen,
      #(stage, case history.get(handle, session) {
        Ok(_) -> Ok("ran")
        Error(reason) -> Error(reason)
      }),
    )
  }
  let reader =
    extension.Extension(..fixture([]), plugins: [
      extension.ToolPlugin("", [], [], [
        #("fixture", fn(context: host.Context, _, _) {
          read(context.storage, "own", context.session)
          read(context.storage, "other", "other")
          Ok(json.null())
        }),
      ]),
      extension.ServicePlugin(
        extension.Service(
          fn(_, _) { extension.Admission(extension.DaemonToken, 0) },
          fn(daemon, _, _, _) {
            read(daemon.storage, "service", "own")
            response.new(204)
            |> response.set_body(mist.Bytes(bytes_tree.new()))
          },
        ),
      ),
    ])
  let composed =
    composition.compose(
      base.contribution(),
      [reader],
      extension.preparation_owner(process.self()),
      ledger,
      "own",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let context =
    host.Context(
      inbox.extension_inbox(),
      mail.letters(),
      "own",
      "/tmp",
      [],
      worktree.capability([], []),
      [],
      fn(_) { Nil },
      fn(_, _, _) { Error("no shell output") },
      fn(_, _, _) { Error("no mail") },
      fn(_, _, _) { Ok(None) },
      fn(_, _) { Ok(None) },
      command.Context(fn(_) { Ok(json.null()) }, "s"),
      fn(_) { Ok(session_control.RunningState(True)) },
      resources.capability(),
      worktree.origins(),
      extension.unscoped(ledger),
    )
  let assert Ok(#(_, route)) =
    find_route(composition.routes(composed), "fixture")
  let assert Ok(_) = route(context, "fixture.go", dynamic.nil())
  heard(seen) |> should.equal(#("own", Ok("ran")))
  heard(seen)
  |> should.equal(#("other", Error("fixture does not declare history")))
  // The refusal is the gate's: the other session is there to read.
  let assert Ok(_) = history.get(storage.host(ledger), "other")
  let assert Ok(service) = extension.service([reader], "fixture")
  service.handle(
    daemon(ledger),
    [],
    request.new() |> request.set_method(http.Post) |> request.set_body(<<>>),
    live(),
  )
  heard(seen)
  |> should.equal(#("service", Error("fixture does not declare history")))
  composition.close(composed)
  store.close(ledger)
}

/// A shared library reads a session's data under its owner's handle, but
/// with the caller's capabilities and bound session, so it keeps the
/// session rule: LCM's graph of another session, and that session's
/// transcript timestamps, are refused to a dependent that does not declare
/// `History`, and read for its own session or with `History`.
pub fn public_features_keep_the_session_rule_test() -> Nil {
  let ledger = history_ledger()
  let dependent = fn(uses) {
    extension.session_storage_of(
      extension.Extension(..fixture(uses), plugins: [
        extension.FeaturePlugin(graph.owner()),
      ]),
      ledger,
      "own",
    )
  }
  // A dependent that declares History reads and writes every session's
  // graph, so it seeds them and answers for each.
  let host = dependent([capability.History])
  let assert Ok(_) = graph.initialise(host)
  // Each session's graph: two leaves over its two transcript rows, and a
  // parent above them.
  let graphs =
    list.map(["own", "other"], fn(id) {
      let assert Ok(_) =
        graph.save_leaves(host, id, [
          graph.Leaf(1, 1, "first of " <> id, False, None),
          graph.Leaf(2, 2, "second of " <> id, False, None),
        ])
      let assert Ok(leaves) = graph.frontier(host, id)
      let assert Ok(parent) =
        graph.save_parent(host, id, leaves, "all " <> id, False, None)
      #(id, parent)
    })
  let reads = fn(handle, id) {
    let assert Ok(parent) = list.key_find(graphs, id)
    let inspect = fn(outcome: Result(a, String)) {
      result.map(outcome, string.inspect)
    }
    [
      inspect(graph.frontier(handle, id)),
      inspect(graph.child_nodes(handle, parent)),
      inspect(graph.children(handle, parent)),
      inspect(
        graph.spans(handle, id, [
          graph.Node(parent, 1, 0, 1_000_000, "", False, None),
        ]),
      ),
      inspect(graph.last_seq(handle, id)),
    ]
  }
  let own = reads(host, "own")
  let other = reads(host, "other")
  list.filter(list.append(own, other), result.is_error) |> should.equal([])
  // Each session's graph differs, so a read says which session it reached.
  list.zip(own, other)
  |> list.filter(fn(pair) { pair.0 == pair.1 })
  |> list.length
  |> should.equal(1)
  let refusal = Error("fixture does not declare history")

  reads(dependent([]), "own") |> should.equal(own)
  reads(dependent([]), "other")
  |> should.equal(list.map(other, fn(_) { refusal }))
  reads(dependent([capability.History]), "own") |> should.equal(own)
  store.close(ledger)
}

/// The refusal a fixture handle gets for an undeclared `capability`.
fn denied(capability: String) -> Result(a, String) {
  Error("fixture does not declare " <> capability)
}
