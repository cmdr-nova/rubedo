//// The host passes an extension only the capabilities it declares in
//// `uses`, even where it builds one context for every extension. A gate
//// that let an undeclared capability through, or denied a declared one,
//// would make the declaration meaningless or break the extension. No daemon
//// scenario reaches the gate: every shipped extension declares what it
//// uses, so only a fixture extension can be refused.

import albedo/daemon/conversation
import albedo/daemon/mail
import albedo/harness/extension/composition
import albedo/harness/extensions/mcp/extension as mcp
import albedo/harness/kernel/journal
import albedo/harness/kernel/resources
import albedo/harness/sdk/capability
import albedo/harness/sdk/command
import albedo/harness/sdk/extension
import albedo/harness/sdk/family
import albedo/harness/sdk/follow
import albedo/harness/sdk/history
import albedo/harness/sdk/host
import albedo/harness/sdk/request_history as requests
import albedo/harness/sdk/search
import albedo/harness/sdk/session_control
import albedo/harness/sdk/session_identity as identity
import albedo/harness/sdk/session_info
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/sdk/tool
import albedo/harness/sdk/transcript
import albedo/harness/worktree
import albedo/openai_api/types
import albedo/transfer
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
          report("state", ran(context.session_state.state(command.Accounts)))
          report(
            "providers",
            Ok(case context.followers {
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
    reads: [],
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
  let assert Ok(ledger) = store.start(":memory:", "")
  let seen = process.new_subject()
  let invalidated = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [reporting("open", all, seen), reporting("closed", [], seen)],
      [],
      [],
      extension.Startup(
        mail.inbox(),
        fn(names, _, _) { process.send(invalidated, names) },
        extension.unscoped(ledger),
      ),
    )
  // Only the extension that declares Invalidate reaches the host's callback.
  process.receive(invalidated, 1000) |> should.equal(Ok(["open"]))
  process.receive(invalidated, 100) |> should.equal(Error(Nil))

  let composed =
    composition.compose(
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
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
      mail.inbox(),
      mail.letters(),
      "s",
      "/tmp",
      [],
      [],
      [],
      [follower()],
      fn(_) { Nil },
      fn(_, _, _) { Error("no shell output") },
      fn(_, _, _) { Error("no mail") },
      fn(_, _, _) { Ok(None) },
      fn(_, _) { Ok(None) },
      command.Context(fn(_) { Ok(json.null()) }),
      fn(_) { Ok(session_control.RunningState(True)) },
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
    mail.inbox(),
    fn(_, _, _) { Error("host upstream") },
    fn(_, _) { [] },
    fn(_, _) { [] },
    fn() { [] },
    fn() { Ok([]) },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_, _) { "" },
    fn(_) { command.Context(fn(_) { Ok(json.null()) }) },
    fn(_) { Ok(session_control.RunningState(True)) },
    fn() { Error(Nil) },
    extension.unscoped(ledger),
  )
}

/// The live request a buffered service is also handed. The fixture service
/// never reads it, and a test cannot open a mist connection.
fn live() -> request.Request(mist.Connection) {
  request.new() |> request.set_body(coerce(Nil))
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "tuple_to_list")
fn record_values(record: a) -> List(dynamic.Dynamic)

/// The host gate denies exactly the fields `capability.fields` lists for
/// each context, which the lint rule also reads, so the gate, the table,
/// and the lint cannot disagree. Each context's field names are listed in
/// declaration order; a new field fails here until it is classified.
pub fn the_gate_denies_exactly_the_fields_the_table_lists_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "")
  let scope = extension.unscoped(ledger)
  let every =
    list.append(capability.fields, capability.functions)
    |> list.map(fn(entry) { entry.2 })
    |> list.unique
  let host_context =
    host.Context(
      mail.inbox(),
      mail.letters(),
      "s",
      "/tmp",
      [coerce(1)],
      [coerce(2)],
      [coerce(3)],
      [follower()],
      fn(_) { Nil },
      fn(_, _, _) { Error("shell") },
      fn(_, _, _) { Error("mail") },
      fn(_, _, _) { Ok(None) },
      fn(_, _) { Ok(None) },
      command.Context(fn(_) { Ok(json.null()) }),
      fn(_) { Ok(session_control.RunningState(True)) },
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
      scope,
    )
  let startup = extension.Startup(mail.inbox(), fn(_, _, _) { Nil }, scope)
  let setup = extension.Setup(mail.inbox(), scope)
  let bindings =
    transfer.BindingsContext(["s"], fn(_) { option.Some("url") }, scope)
  let contexts = [
    #(
      "host.Context",
      [
        "inbox", "letters", "session", "workspace", "searches", "worktrees",
        "imagegens", "followers", "progress", "read_shell_output", "send_mail",
        "ask_moved", "correspondents", "session_state", "control", "storage",
      ],
      record_values(host_context),
      fn(fixture) { record_values(extension.gate_host(host_context, fixture)) },
    ),
    #(
      "extension.Daemon",
      [
        "home", "inbox", "upstream", "models", "efforts", "sessions", "searches",
        "invalidate", "tell_refused", "hook_gone", "session_state", "control",
        "intake_port", "storage",
      ],
      record_values(daemon),
      fn(fixture) { record_values(extension.gate_daemon(daemon, fixture)) },
    ),
    #(
      "extension.Preparation",
      [
        "owner", "letters", "session", "workspace", "editor_overlay",
        "intake_port", "storage",
      ],
      record_values(preparation),
      fn(fixture) {
        record_values(extension.gate_preparation(preparation, fixture))
      },
    ),
    #(
      "extension.Startup",
      ["inbox", "invalidate", "storage"],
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
      let expected =
        list.filter_map(capability.fields, fn(field) {
          case field.0 == context && field.2 == wanted {
            True -> Ok(field.1)
            False -> Error(Nil)
          }
        })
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
    reads: [],
    uses:,
  )
}

/// The SDK functions `capability.functions` lists check the handle the host
/// built for the calling extension, so holding a handle does not let an
/// extension that does not declare their capability list sessions or change
/// another session's family row. A host handle may call them all.
pub fn capability_functions_refuse_a_handle_whose_extension_does_not_declare_them_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "")
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(storage.host(ledger))
  let silent = extension.storage_of(fixture([]), ledger)
  let declaring =
    extension.storage_of(
      fixture([capability.Sessions, capability.SessionControl]),
      ledger,
    )
  let sessions = "fixture does not declare sessions"
  let control = "fixture does not declare session_control"
  history.sessions(silent, "") |> should.equal(Error(sessions))
  family.children(silent, "s") |> should.equal(Error(sessions))
  family.set_role(silent, "s", "lead") |> should.equal(Error(control))
  family.set_verifier(silent, "s", "true") |> should.equal(Error(control))
  history.sessions(declaring, "") |> should.equal(Ok([]))
  family.children(declaring, "s") |> should.equal(Ok([]))
  family.set_role(declaring, "s", "lead") |> should.equal(Ok(Nil))
  family.set_verifier(declaring, "s", "true") |> should.equal(Ok(Nil))
  history.sessions(storage.host(ledger), "") |> should.equal(Ok([]))
  store.close(ledger)
}

/// Every recorded kernel is keyed by its session's ID, so the listing is
/// gated under `Sessions` like any other listing of sessions.
pub fn recorded_kernels_refuse_a_handle_without_sessions_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "")
  resources.recorded_kernels(extension.storage_of(fixture([]), ledger))
  |> should.equal(Error("fixture does not declare sessions"))
  resources.recorded_kernels(extension.storage_of(
    fixture([capability.Sessions]),
    ledger,
  ))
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
  let assert Ok(ledger) = store.start(":memory:", "")
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(storage.host(ledger))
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

/// Each `capability.session_functions` read of `session` through `handle`,
/// by name, with whether it ran or the refusal it answered.
fn history_reads(
  handle: storage.Storage,
  session: String,
) -> List(#(String, Result(Nil, String))) {
  let ran = fn(outcome: Result(a, String)) {
    case outcome {
      Ok(_) -> Ok(Nil)
      Error(reason) -> Error(reason)
    }
  }
  let forged = transcript.Snapshot(session, 0, 0)
  [
    #("history.get", ran(history.get(handle, session))),
    #("history.acp_marker", ran(history.acp_marker(handle, session))),
    #("history.snapshot", ran(history.snapshot(handle, session))),
    #("history.source_stats", ran(history.source_stats(handle, forged, 0))),
    #(
      "history.latest_user_seq",
      ran(history.latest_user_seq(handle, forged, 1)),
    ),
    #("history.rows_before", ran(history.rows_before(handle, forged, 1))),
    #(
      "history.fold_sources",
      ran(
        history.fold_sources(handle, forged, 0, 0, Nil, fn(acc, _) {
          transcript.Continue(acc)
        }),
      ),
    ),
    #(
      "history.uploaded_image",
      ran(history.uploaded_image(handle, session, Some(1), 0, 0)),
    ),
    #(
      "tool.transcript_read",
      ran(tool.transcript_read(handle, session, 0, None, 0, 10)),
    ),
    #(
      "tool.source_page",
      ran(tool.source_page(handle, forged, 0, 0, "row", 0, 10)),
    ),
    #(
      "search.transcript_grep",
      ran(search.transcript_grep(handle, session, "x", 5, 0, None, None, False)),
    ),
    #("search.running_call", ran(search.running_call(handle, session))),
    #("request_history.last_turn", ran(requests.last_turn(handle, session))),
    #("journal.recent", ran(journal.recent(handle, session, 5))),
    #("journal.unfinished", ran(journal.unfinished(handle, session))),
    #("journal.get", ran(journal.get(handle, session <> "/cell"))),
  ]
}

/// The names of the `history_reads` that the gate refused.
fn refused(reads: List(#(String, Result(Nil, String)))) -> List(String) {
  list.filter_map(reads, fn(read) {
    case read.1 {
      Error(reason) ->
        case string.contains(reason, "does not declare history") {
          True -> Ok(read.0)
          False -> Error(Nil)
        }
      Ok(_) -> Error(Nil)
    }
  })
}

/// Two sessions, `own` and `other`, each with one saved kernel cell.
fn history_ledger() -> store.Store {
  let assert Ok(ledger) = store.start(":memory:", "")
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = journal.initialise(storage.host(ledger))
  session(ledger, "own")
  session(ledger, "other")
  let assert Ok(_) =
    store.write(
      ledger,
      "INSERT INTO cells(id,session,source,status) VALUES(?,?,'1','saved'),(?,?,'2','saved')",
      [
        sqlight.text("own/cell"),
        sqlight.text("own"),
        sqlight.text("other/cell"),
        sqlight.text("other"),
      ],
    )
  ledger
}

/// A handle the host binds to a session reads that session's stored
/// history without a capability, but another session's only when its
/// extension declares `History`. An unbound handle, such as a service's,
/// reads none without it. A host handle reads any session.
pub fn history_reads_of_another_session_need_history_test() -> Nil {
  let ledger = history_ledger()
  let bound = extension.session_storage_of(fixture([]), ledger, "own")
  let declaring =
    extension.session_storage_of(fixture([capability.History]), ledger, "own")
  let unbound = extension.storage_of(fixture([]), ledger)
  let everything =
    list.map(history_reads(storage.host(ledger), "own"), fn(read) { read.0 })

  refused(history_reads(bound, "own")) |> should.equal([])
  refused(history_reads(bound, "other")) |> should.equal(everything)
  refused(history_reads(unbound, "own")) |> should.equal(everything)
  refused(history_reads(declaring, "other")) |> should.equal([])
  refused(history_reads(storage.host(ledger), "other")) |> should.equal([])
  // A trace is read by its cell's ID, so it answers nothing for another
  // session's cell.
  journal.saved_trace(bound, "other/cell") |> should.equal(None)
  store.close(ledger)
}

/// Searching every session's messages both discovers other sessions and
/// reads their transcripts, so `search.fold` needs `Sessions` and
/// `History`.
pub fn searching_every_session_needs_sessions_and_history_test() -> Nil {
  let ledger = history_ledger()
  let fold = fn(uses) {
    search.fold(
      extension.session_storage_of(fixture(uses), ledger, "own"),
      search.Beyond("own", ""),
      "x",
      0,
      fn(_, _) { True },
      fn(count, _) { count + 1 },
    )
  }
  fold([capability.Sessions])
  |> should.equal(Error("fixture does not declare history"))
  fold([capability.History])
  |> should.equal(Error("fixture does not declare sessions"))
  fold([capability.History, capability.Sessions]) |> should.equal(Ok(0))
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
      [reader],
      extension.preparation_owner(process.self()),
      ledger,
      "own",
      "/tmp",
    )
  let context =
    host.Context(
      mail.inbox(),
      mail.letters(),
      "own",
      "/tmp",
      [],
      [],
      [],
      [],
      fn(_) { Nil },
      fn(_, _, _) { Error("no shell output") },
      fn(_, _, _) { Error("no mail") },
      fn(_, _, _) { Ok(None) },
      fn(_, _) { Ok(None) },
      command.Context(fn(_) { Ok(json.null()) }),
      fn(_) { Ok(session_control.RunningState(True)) },
      extension.unscoped(ledger),
    )
  let assert Ok(#(_, route)) =
    find_route(composition.routes(composed), "fixture")
  let assert Ok(_) = route(context, "fixture.go", dynamic.nil())
  heard(seen) |> should.equal(#("own", Ok("ran")))
  heard(seen)
  |> should.equal(#("other", Error("fixture does not declare history")))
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
