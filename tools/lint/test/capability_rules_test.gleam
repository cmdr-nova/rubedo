//// Parses fixture extensions to check the capability rule: a capability
//// field read from a host context needs the directory's `pub const uses`,
//// a declared capability must be read, and only the declared constant may
//// name them.

import albedo_lint/index
import albedo_lint/rules/extension_capability
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const host = "import albedo/harness/sdk/host\n"

const sdk = "import albedo/harness/sdk/extension\n"

const declare = "import albedo/harness/sdk/capability\n"

pub fn main() {
  let assert [root] = argv.load().arguments

  // A route reads a capability field of its annotated context.
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn route(context: host.Context, method, args) { context.control }",
    1,
  )
  check(
    root,
    "alpha/route.gleam",
    host
      <> declare
      <> "pub const uses = [capability.SessionControl]\npub fn route(context: host.Context, method, args) { context.control }",
    0,
  )
  // Plain data needs no declaration.
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn route(context: host.Context, method, args) { #(context.session, context.workspace, context.storage) }",
    0,
  )
  // An extension directory shares one declaration.
  check_with(
    root,
    [
      #(
        "src/albedo/harness/extensions/alpha/extension.gleam",
        declare <> "pub const uses = [capability.Inbox]",
      ),
    ],
    "src/albedo/harness/extensions/alpha/service.gleam",
    sdk <> "pub fn post(daemon: extension.Daemon) { daemon.inbox }",
    0,
  )
  // A declared capability no module reads, and a name that is none.
  check(
    root,
    "alpha/extension.gleam",
    declare <> "pub const uses = [capability.Inbox]",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    declare <> "pub const uses = [capability.Everything]",
    1,
  )
  // Only the declared constant names capabilities.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub fn build() { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], reads: [], uses: [capability.Inbox]) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn build() { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], reads: [], uses: []) }",
    0,
  )

  // Callbacks the SDK calls with a context need no annotation.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.StartupPlugin(fn(startup) { startup.invalidate([], [], False) Ok([]) }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.StartupPlugin(start: fn(startup) { Ok(startup.storage) }) }",
    0,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.OwnedManagedPlugin(fn(preparation) { preparation.editor_overlay() }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    "import albedo/harness/sdk/service\npub fn plugin() { service.json(1024, fn(daemon, path, request) { daemon.sessions() }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ToolPlugin(\"\", [], [], [#(\"alpha\", fn(context, method, args) { context.read_shell_output(\"\", 0, 1) })]) }",
    1,
  )
  check(
    root,
    "alpha/transfer.gleam",
    "import albedo/transfer\npub fn adapter(a) { transfer.Adapter(..a, bindings: fn(context) { context.intake_url(\"/\") }) }",
    1,
  )

  // A record pattern of a context, an alias of a context variable, an
  // aliased module, and an unqualified type each read it.
  check(
    root,
    "alpha/service.gleam",
    sdk
      <> "pub fn go(daemon: extension.Daemon) { let extension.Daemon(control:, ..) = daemon control }",
    1,
  )
  check(
    root,
    "alpha/service.gleam",
    sdk <> "pub fn go(daemon: extension.Daemon) { let d = daemon d.upstream }",
    1,
  )
  check(
    root,
    "alpha/route.gleam",
    "import albedo/harness/sdk/host as h\npub fn go(c: h.Context) { c.send_mail }",
    1,
  )
  check(
    root,
    "alpha/service.gleam",
    "import albedo/harness/sdk/extension.{type Daemon}\npub fn go(d: Daemon) { d.models }",
    1,
  )

  // Another record's field of the same name is not a capability, and a
  // shadowed name no longer holds the context.
  check(
    root,
    "alpha/owned.gleam",
    "pub fn go(handle: Handle) { handle.control }",
    0,
  )
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn go(context: host.Context) { let context = other(context) context.control }",
    0,
  )
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn go(context: host.Context) { case lookup() { Ok(context) -> context.control _ -> 0 } }",
    0,
  )

  // Core code is not an extension.
  check_at(
    root,
    "src/albedo/daemon/routes.gleam",
    host <> "pub fn go(context: host.Context) { context.control }",
    0,
  )
}

fn check_with(
  root: String,
  others: List(#(String, String)),
  path: String,
  source: String,
  count: Int,
) {
  list.each(others, fn(other) { write(root, other.0, other.1) })
  check_at(root, path, source, count)
  list.each(others, fn(other) {
    let assert Ok(_) = simplifile.delete(root <> "/" <> other.0)
  })
  Nil
}

fn check(root: String, relative: String, source: String, count: Int) {
  check_at(root, "src/albedo/harness/extensions/" <> relative, source, count)
}

/// Check a source written at a path relative to the fixture root, then
/// remove it.
fn check_at(root: String, path: String, source: String, count: Int) {
  write(root, path, source)
  let indexed = index.build(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(extension_capability.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}

fn write(root: String, path: String, source: String) {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
