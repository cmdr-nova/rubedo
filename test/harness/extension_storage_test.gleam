//// Each extension's callbacks must see a storage handle scoped to that
//// extension, even where the host builds one context for every extension.
//// A handle scoped to the wrong extension would let the table declaration
//// and the code that uses it disagree. No daemon scenario observes the
//// scope, because nothing checks it at run time.
////
//// A public feature runs its SQL under its owner's handle, even when another
//// extension calls it: snapcompact's text fallback calls rolling's strategy,
//// and persistent-agent calls the LCM graph.

import albedo/daemon/command_state
import albedo/daemon/core_store
import albedo/daemon/family as daemon_family
import albedo/daemon/mail
import albedo/daemon/session_control
import albedo/harness/extension/composition
import albedo/harness/extension/selection
import albedo/harness/extensions
import albedo/harness/extensions/lcm/graph
import albedo/harness/extensions/lcm/memory as lcm_memory
import albedo/harness/extensions/persistent_agent/extension as persistent_agent
import albedo/harness/extensions/rolling/strategy as rolling
import albedo/harness/extensions/snapcompact/extension as snapcompact
import albedo/harness/kernel/base
import albedo/harness/kernel/resources
import albedo/harness/runtime
import albedo/harness/sdk/capability
import albedo/harness/sdk/command
import albedo/harness/sdk/compaction
import albedo/harness/sdk/extension
import albedo/harness/sdk/hook
import albedo/harness/sdk/host
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/worktree
import albedo_model as types
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import harness/session_fixture
import sqlight

/// An extension whose setup, startup, route, prepared contribution, and
/// schedule each report the scope they were given to `seen`.
fn reporting(
  name: String,
  seen: process.Subject(#(String, String, List(String))),
) -> extension.Extension {
  let report = fn(stage, scope) {
    process.send(seen, #(
      name <> " " <> stage,
      storage.extension(scope),
      storage.tables(scope),
    ))
  }
  extension.Extension(
    name,
    name,
    [],
    [
      extension.StartupPlugin(fn(startup) {
        report("startup", startup.storage)
        Ok([])
      }),
      extension.ToolPlugin("", [], [], [
        #(name, fn(context: host.Context, _, _) {
          report("route", context.storage)
          Ok(json.null())
        }),
      ]),
      extension.ManagedPlugin(fn(preparation) {
        report("prepare", preparation.storage)
        Ok(extension.empty())
      }),
      extension.SchedulePlugin(fn(scope, _) {
        report("schedule", scope)
        Ok([])
      }),
    ],
    fn(setup) {
      report("setup", setup.storage)
      Ok(Nil)
    },
    tables: [name <> "_items"],
    uses: [],
  )
}

fn heard(
  seen: process.Subject(#(String, String, List(String))),
) -> #(String, String, List(String)) {
  let assert Ok(value) = process.receive(seen, 1000)
  value
}

pub fn every_callback_sees_its_own_extensions_storage_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let seen = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [reporting("alpha", seen), reporting("beta", seen)],
      [],
      [],
      extension.Startup(
        mail.inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  heard(seen) |> should.equal(#("alpha setup", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta setup", "beta", ["beta_items"]))
  heard(seen) |> should.equal(#("alpha startup", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta startup", "beta", ["beta_items"]))

  let composed =
    composition.compose(
      base.contribution(),
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      selection.capability([], []),
      worktree.capability([], []),
    )
  heard(seen) |> should.equal(#("alpha prepare", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta prepare", "beta", ["beta_items"]))

  // One context for the whole composition, as the kernel's routes get.
  let context =
    host.Context(
      mail.inbox(),
      mail.letters(),
      "s",
      "/tmp",
      [],
      worktree.capability([], []),
      [],
      fn(_) { Nil },
      fn(_, _, _) { Error("no shell output") },
      fn(_, _, _) { Error("no mail") },
      fn(_, _, _) { Ok(None) },
      daemon_family.correspondents(ledger),
      command_state.context("s"),
      session_control.call,
      resources.capability(),
      worktree.origins(),
      extension.unscoped(ledger),
    )
  list.each(["alpha", "beta"], fn(name) {
    let assert Ok(#(_, handle)) =
      list.find(composition.routes(composed), fn(route) { route.0 == name })
    let assert Ok(_) = handle(context, name <> ".go", dynamic.nil())
    Nil
  })
  heard(seen) |> should.equal(#("alpha route", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta route", "beta", ["beta_items"]))

  list.each(extension.schedules(installed), fn(due) {
    let assert Ok([]) = due(ledger, 0)
    Nil
  })
  heard(seen) |> should.equal(#("alpha schedule", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta schedule", "beta", ["beta_items"]))
  composition.close(composed)
  store.close(ledger)
}

/// The shipped dependents declare the owners of the features they call, and
/// the host grants their handles those owners and no others.
pub fn dependents_are_granted_the_owners_they_declare_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let as_owner = fn(dependent, owner) {
    storage.as_owner(extension.storage_of(dependent, ledger), owner, None)
    |> result.map(fn(scope) {
      #(storage.extension(scope), storage.tables(scope))
    })
  }
  as_owner(snapcompact.extension(), rolling.owner())
  |> should.equal(Ok(#("rolling", rolling.tables)))
  as_owner(snapcompact.memory(), rolling.owner())
  |> should.equal(Ok(#("rolling", rolling.tables)))
  as_owner(persistent_agent.extension(), graph.owner())
  |> should.equal(Ok(#("lcm-memory", graph.tables)))
  // The owner's own handle is already the owner's.
  as_owner(lcm_memory.extension(), graph.owner())
  |> should.equal(Ok(#("lcm-memory", graph.tables)))
  // A grant names one owner, not every public feature.
  as_owner(snapcompact.extension(), graph.owner()) |> should.be_error
  as_owner(persistent_agent.extension(), rolling.owner()) |> should.be_error
  store.close(ledger)
}

/// An extension that runs rolling's public strategy as its own compaction,
/// as snapcompact's text fallback does, with no tables of its own.
fn dependent(plugins: List(extension.Plugin)) -> extension.Extension {
  extension.Extension(
    "dependent",
    "Runs rolling's strategy",
    [],
    [
      extension.CompactionPlugin(
        rolling.strategy(fn() { Ok(rolling.Config(Some(10_000), 90, 25)) }),
      ),
      ..plugins
    ],
    fn(setup: extension.Setup) { rolling.initialise(setup.storage) },
    tables: [],
    uses: [],
  )
}

fn history() -> List(types.Input) {
  list.flat_map(["1", "2", "3", "4"], fn(turn) {
    [
      types.User("u" <> turn <> " " <> string.repeat("a", 380)),
      types.Assistant("a" <> turn <> " " <> string.repeat("b", 380)),
    ]
  })
}

/// The dependent's compaction writes rolling's table and its projection
/// reads it back, under the handle the grant gives it.
pub fn a_dependent_reaches_the_owners_tables_through_its_grant_test() -> Nil {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(
        [dependent([extension.FeaturePlugin(rolling.owner())])],
        ["dependent"],
      ),
    )
  session_fixture.initialise(host)
  session_fixture.create(host, "dependent-test", "/tmp")
  let assert Ok(session) = runtime.open_session(host, "dependent-test", "/tmp")
  let assert Ok(_) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(session),
      "model-a",
      "model-a",
      None,
      "",
      fn(_) { Ok(compaction.Summary("folded facts", False, None)) },
      history(),
    )
  let assert Ok(["folded facts"]) =
    store.query(runtime.ledger(host), fn(db) {
      sqlight.query(
        "SELECT summary FROM rolling_compaction_state WHERE session='dependent-test'",
        db,
        [],
        decode.field(0, decode.string, decode.success),
      )
    })
  let assert Ok([types.User(summary), ..]) =
    runtime.prepare_history_with(
      host,
      runtime.prepared(session),
      "model-a",
      "",
      fn(_) { Error(compaction.Failed("must not summarize")) },
      history(),
    )
  string.contains(summary, "folded facts") |> should.be_true
  runtime.stop(host)
}

/// Without the grant, rolling refuses the caller's handle rather than run its
/// SQL under it: the dependent's setup fails and the host quarantines it.
pub fn a_dependent_without_the_grant_is_refused_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let assert Ok(#([], [quarantined])) =
    extension.install(
      [dependent([])],
      [],
      [],
      extension.Startup(
        mail.inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  string.contains(string.inspect(quarantined), "FeaturePlugin")
  |> should.be_true
  store.close(ledger)
}

/// What a callback saw as its `storage`: the handle's extension and
/// tables, whether it may call a `Sessions` function, and which of two
/// sessions it may read without `History`.
type Saw {
  Saw(
    name: String,
    tables: List(String),
    sessions: Bool,
    reads_s: Bool,
    reads_t: Bool,
  )
}

fn saw_handle(handle: storage.Storage) -> Saw {
  Saw(
    storage.extension(handle),
    storage.tables(handle),
    storage.permit(handle, "albedo/harness/sdk/history", "sessions")
      |> result.is_ok,
    storage.permit_session(handle, "albedo/harness/sdk/history", "get", "s")
      |> result.is_ok,
    storage.permit_session(handle, "albedo/harness/sdk/history", "get", "t")
      |> result.is_ok,
  )
}

/// An extension whose one command reports, from `run` and from its skill
/// activation, the handle its context carried.
fn commanding(
  name: String,
  uses: List(capability.Capability),
  seen: process.Subject(#(String, Saw)),
) -> extension.Extension {
  let item =
    command.Command(
      "/" <> name,
      name,
      command.skill_arguments(),
      True,
      True,
      False,
      Some(fn(invocation: command.Invocation, _) {
        process.send(seen, #(
          name <> " activation",
          saw_handle(invocation.storage),
        ))
        Error("reported")
      }),
      fn(invocation: command.Invocation, _, _) {
        process.send(seen, #(name <> " run", saw_handle(invocation.storage)))
        Ok(command.Data(json.null()))
      },
    )
  extension.Extension(
    name,
    name,
    [],
    [
      extension.ManagedPlugin(fn(_) {
        Ok(extension.Managed(..extension.empty(), commands: [item]))
      }),
    ],
    fn(_) { Ok(Nil) },
    tables: [name <> "_items"],
    uses:,
  )
}

fn heard_command(seen: process.Subject(#(String, Saw))) -> #(String, Saw) {
  let assert Ok(value) = process.receive(seen, 1000)
  value
}

/// A command and its skill activation run with their own extension's handle
/// and capabilities, bound to the session that calls them, though the host
/// passes every command the same handle-free context. Commands capture no
/// handle (robot-docs/extensions.md), so one bound to the wrong extension or
/// session would read another extension's tables or session's history.
pub fn commands_see_their_own_extensions_handle_bound_to_the_caller_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let seen = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [
        commanding("alpha", [capability.Sessions], seen),
        commanding("beta", [], seen),
      ],
      [],
      [],
      extension.Startup(
        mail.inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  let composed =
    composition.compose(
      base.contribution(),
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      selection.capability([], []),
      worktree.capability([], []),
    )
  let expected = [
    #("alpha", fn(session) {
      Saw("alpha", ["alpha_items"], True, session == "s", session == "t")
    }),
    #("beta", fn(session) {
      Saw("beta", ["beta_items"], False, session == "s", session == "t")
    }),
  ]
  // The handle reads the session the command is called for, not the one
  // the composition was prepared for.
  list.each(["s", "t"], fn(session) {
    let context = command_state.context(session)
    let commands = composition.commands(composed)
    list.each(expected, fn(entry) {
      let #(name, wanted) = entry
      let assert Ok(item) =
        list.find(commands, fn(item) { item.name == "/" <> name })
      let assert Ok(_) = item.run(context, command.ModelCall, dict.new())
      heard_command(seen) |> should.equal(#(name <> " run", wanted(session)))
      let assert Some(activate) = item.skill_activation
      let assert Error("reported") = activate(context, "")
      heard_command(seen)
      |> should.equal(#(name <> " activation", wanted(session)))
    })
    // The HTTP catalog reads the same commands through command_entries, after
    // the harness base's /kernel, which every composition has.
    let assert [#("python", kernel), ..entries] =
      composition.command_entries(composed)
    kernel.name |> should.equal("/kernel")
    list.each(entries, fn(entry) {
      let #(owner, item) = entry
      let assert Ok(wanted) = list.key_find(expected, owner)
      let assert Ok(_) = item.run(context, command.ModelCall, dict.new())
      heard_command(seen) |> should.equal(#(owner <> " run", wanted(session)))
    })
  })
  composition.close(composed)
  store.close(ledger)
}

/// An extension whose hook reports the session and handle its context
/// carried.
/// An extension whose hook reports what it is asked with: a static
/// `HookPlugin`, or a managed contribution's hook.
fn hooking(
  name: String,
  uses: List(capability.Capability),
  managed: Bool,
  seen: process.Subject(#(String, String, String, Saw)),
) -> extension.Extension {
  let ask = fn(context: hook.Context, _event) {
    process.send(seen, #(
      name,
      context.session,
      context.workspace,
      saw_handle(context.storage),
    ))
    hook.proceed
  }
  extension.Extension(
    name,
    name,
    [],
    [
      case managed {
        True ->
          extension.ManagedPlugin(fn(_) {
            Ok(extension.Managed(..extension.empty(), hook: Some(ask)))
          })
        False -> extension.HookPlugin(ask)
      },
    ],
    fn(_) { Ok(Nil) },
    tables: [name <> "_items"],
    uses:,
  )
}

/// Hooks capture no handle (robot-docs/hooks.md): each is asked with its
/// own extension's handle and capabilities, bound to the session whose turn
/// asks, though the composition was prepared once. A hook asked with
/// another extension's handle, or one bound to the preparing session, would
/// read the wrong extension's tables or the wrong session's history. A
/// static hook is asked exactly as a managed one is.
pub fn hooks_see_their_own_extensions_handle_bound_to_the_caller_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let seen = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [
        hooking("alpha", [capability.Sessions], False, seen),
        hooking("beta", [], True, seen),
      ],
      [],
      [],
      extension.Startup(
        mail.inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  let composed =
    composition.compose(
      base.contribution(),
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      selection.capability([], []),
      worktree.capability([], []),
    )
  list.each(["s", "t"], fn(session) {
    hook.ask(
      composition.hooks(composed, session, "/w/" <> session),
      hook.Prompted(""),
    ).verdict
    |> should.equal(hook.proceed)
    let wanted = fn(name, tables, sessions) {
      #(
        name,
        session,
        "/w/" <> session,
        Saw(name, tables, sessions, session == "s", session == "t"),
      )
    }
    let assert Ok(alpha) = process.receive(seen, 1000)
    alpha |> should.equal(wanted("alpha", ["alpha_items"], True))
    let assert Ok(beta) = process.receive(seen, 1000)
    beta |> should.equal(wanted("beta", ["beta_items"], False))
  })
  composition.close(composed)
  store.close(ledger)
}

/// An extension whose hook blocks every event with its own name, as a
/// static `HookPlugin` or from a managed contribution.
fn blocking(name: String, managed: Bool) -> extension.Extension {
  let ask = fn(_context, _event) {
    hook.Verdict(..hook.proceed, block: Some(name))
  }
  extension.Extension(
    name,
    name,
    [],
    [
      case managed {
        True ->
          extension.ManagedPlugin(fn(_) {
            Ok(extension.Managed(..extension.empty(), hook: Some(ask)))
          })
        False -> extension.HookPlugin(ask)
      },
    ],
    fn(_) { Ok(Nil) },
    tables: [],
    uses: [],
  )
}

/// Hooks are asked in extension order whether they are static or managed
/// (robot-docs/hooks.md): the first block wins, so a static hook asked ahead
/// of an earlier extension's managed one would steer the turn instead of it,
/// as a checklist reminder would replace the agents verifier's failure.
pub fn hooks_are_asked_in_extension_order_static_or_managed_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  list.each([True, False], fn(first_managed) {
    let assert Ok(#(installed, [])) =
      extension.install(
        [blocking("first", first_managed), blocking("second", !first_managed)],
        [],
        [],
        extension.Startup(
          mail.inbox(),
          fn(_, _, _) { Nil },
          selection.capability([], []),
          extension.unscoped(ledger),
        ),
      )
    let composed =
      composition.compose(
        base.contribution(),
        installed,
        extension.preparation_owner(process.self()),
        ledger,
        "s",
        "/tmp",
        selection.capability([], []),
        worktree.capability([], []),
      )
    let hooks = composition.hooks(composed, "s", "/tmp")
    list.map(hooks, fn(item) { item.0 }) |> should.equal(["first", "second"])
    let answer = hook.ask(hooks, hook.Prompted(""))
    answer.verdict.block |> should.equal(Some("first"))
    answer.by |> should.equal("first")
    composition.close(composed)
  })
  store.close(ledger)
}
