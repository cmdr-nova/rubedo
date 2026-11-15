//// Each extension's callbacks must see a storage handle scoped to that
//// extension, even where the host builds one context for every extension.
//// A handle scoped to the wrong extension would let the table declaration
//// and the code that uses it disagree. No shipped extension declares tables
//// yet, so no daemon scenario observes the scope.

import albedo/daemon/command_state
import albedo/daemon/family as daemon_family
import albedo/daemon/mail
import albedo/daemon/session_control
import albedo/harness/extension/composition
import albedo/harness/sdk/extension
import albedo/harness/sdk/host
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/dynamic
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None}
import gleeunit/should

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
      extension.ScopedManagedPlugin(fn(scope, _, _) {
        report("prepare", scope)
        Ok(extension.empty())
      }),
      extension.ScopedSchedulePlugin(fn(scope, _) {
        report("schedule", scope)
        Ok([])
      }),
    ],
    fn(setup) {
      report("setup", setup.storage)
      Ok(Nil)
    },
    tables: [name <> "_items"],
  )
}

fn heard(
  seen: process.Subject(#(String, String, List(String))),
) -> #(String, String, List(String)) {
  let assert Ok(value) = process.receive(seen, 1000)
  value
}

pub fn every_callback_sees_its_own_extensions_storage_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "")
  let seen = process.new_subject()
  let assert Ok(#(installed, [])) =
    extension.install(
      [reporting("alpha", seen), reporting("beta", seen)],
      [],
      [],
      extension.Startup(
        ledger,
        mail.inbox(),
        fn(_, _, _) { Nil },
        extension.unscoped(ledger),
      ),
    )
  heard(seen) |> should.equal(#("alpha setup", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta setup", "beta", ["beta_items"]))
  heard(seen) |> should.equal(#("alpha startup", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta startup", "beta", ["beta_items"]))

  let composed =
    composition.compose(
      installed,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
    )
  heard(seen) |> should.equal(#("alpha prepare", "alpha", ["alpha_items"]))
  heard(seen) |> should.equal(#("beta prepare", "beta", ["beta_items"]))

  // One context for the whole composition, as the kernel's routes get.
  let context =
    host.Context(
      ledger,
      mail.inbox(),
      mail.letters(),
      "s",
      "/tmp",
      [],
      [],
      [],
      [],
      fn(_) { Nil },
      fn(_, _, _) { Error("no shell output") },
      fn(_, _, _) { Error("no mail") },
      fn(_, _, _) { Ok(None) },
      daemon_family.correspondents(ledger),
      command_state.context("s"),
      session_control.call,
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
