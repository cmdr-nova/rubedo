//// Runs both process-wide registration checks on fixture sources: the glinter
//// rule over Gleam bindings and APIs, and the Erlang text scan. Daemon
//// scenarios cannot exercise lint policy.

import albedo_lint/erlang_registrations.{Stale, Unreviewed}
import albedo_lint/index
import albedo_lint/registrations.{Allowed, Cache, Lock}
import albedo_lint/rules/process_registration
import argv
import glance
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const extension = "extensions/alpha/src/albedo_ext_alpha/"

const package = "packages/beta/"

pub fn main() {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) {
  let assert Ok(_) = simplifile.create_directory_all(root)
  gleam_rule(root <> "/gleam")
  erlang_check(root <> "/erlang")
}

fn gleam_rule(root: String) {
  write(root, "extensions/alpha/gleam.toml", "name = \"albedo_ext_alpha\"\n")
  let allowed = [
    Allowed(extension <> "cache.gleam", "persistent_term:get", Cache, "test"),
    Allowed(
      extension <> "cache.gleam",
      "gleam/erlang/process.named_subject",
      Cache,
      "test",
    ),
  ]
  // Bindings to each facility, including ets:new whose options are not visible.
  gleam(
    root,
    allowed,
    extension <> "bindings.gleam",
    "@external(erlang, \"erlang\", \"register\")\nfn a() -> Nil\n@external(erlang, \"erlang\", \"whereis\")\nfn b() -> Nil\n@external(erlang, \"global\", \"whereis_name\")\nfn c() -> Nil\n@external(erlang, \"persistent_term\", \"put\")\nfn d() -> Nil\n@external(erlang, \"ets\", \"new\")\nfn e() -> Nil\n@external(erlang, \"application\", \"get_env\")\nfn f() -> Nil\n@external(erlang, \"albedo_process@registry\", \"lookup\")\nfn g() -> Nil\n@external(erlang, \"gen_server\", \"start_link\")\nfn h() -> Nil\n@external(erlang, \"supervisor\", \"start_link\")\nfn i() -> Nil\n@external(erlang, \"erlang\", \"registered\")\nfn j() -> Nil\n@external(erlang, \"ets\", \"lookup\")\nfn k() -> Nil\n@external(erlang, \"ets\", \"insert\")\nfn l() -> Nil\n@external(erlang, \"ets\", \"whereis\")\nfn m() -> Nil\n@external(erlang, \"ets\", \"tab2list\")\nfn n() -> Nil\n@external(erlang, \"pg\", \"join\")\nfn o() -> Nil\n@external(erlang, \"sqlight_ffi\", \"exec\")\nfn p() -> Nil",
    16,
  )
  // Ordinary natives and process-dictionary access are not registrations.
  gleam(
    root,
    allowed,
    extension <> "bindings.gleam",
    "@external(erlang, \"erlang\", \"put\")\nfn a() -> Nil\n@external(erlang, \"ets\", \"info\")\nfn b() -> Nil\n@external(erlang, \"lists\", \"sort\")\nfn c() -> Nil\n@external(javascript, \"global\", \"x\")\nfn d() -> Nil\n@external(erlang, \"gen_server\", \"call\")\nfn e() -> Nil",
    0,
  )
  // gleam_erlang and gleam_otp naming APIs, through aliases and unqualified
  // imports.
  gleam(
    root,
    allowed,
    "src/albedo_sdk/names.gleam",
    "import gleam/erlang/process\nimport gleam/otp/actor as otp\nimport gleam/erlang/process.{named} as p\npub fn a(n) { process.named_subject(n) }\npub fn b(n, builder) { builder |> otp.named(n) }\npub fn c(n) { p.register(process.self(), n) }",
    4,
  )
  // Every keyed registry operation counts; building a handle does not.
  gleam(
    root,
    allowed,
    "src/albedo_sdk/keyed.gleam",
    "import albedo_process/registry.{call_with}\nimport albedo_process/registry as keyed\npub fn a(t) { keyed.new(t) }\npub fn b(r, k) { keyed.register(r, k, 1) }\npub fn c(r, k) { keyed.lookup(r, k) }\npub fn d(r, k) { keyed.forget(r, k) }\npub fn e(r, k) { keyed.call(r, k, missing: 0, crashed: 0) }",
    5,
  )
  // factory_supervisor.get_by_name builds a handle from a registered name.
  gleam(
    root,
    allowed,
    extension <> "factory.gleam",
    "import gleam/otp/factory_supervisor as factory\npub fn a(n) { factory.get_by_name(n) }",
    1,
  )
  gleam(
    root,
    allowed,
    extension <> "factory.gleam",
    "import gleam/otp/factory_supervisor.{get_by_name}\npub fn a(n) { get_by_name(n) }",
    1,
  )
  // A local module that happens to share a final segment is not gleam_erlang.
  gleam(
    root,
    allowed,
    extension <> "names.gleam",
    "import alpha/process\nimport gleam/erlang/process as erlang_process\npub fn a(n) { process.named_subject(n) }\npub fn b() { erlang_process.self() }",
    0,
  )
  // Reviewed uses pass only at their own path and for their own target.
  gleam(
    root,
    allowed,
    extension <> "cache.gleam",
    "import gleam/erlang/process\n@external(erlang, \"persistent_term\", \"get\")\nfn a() -> Nil\npub fn b(n) { process.named_subject(n) }",
    0,
  )
  gleam(
    root,
    allowed,
    extension <> "cache.gleam",
    "@external(erlang, \"persistent_term\", \"put\")\nfn a() -> Nil",
    1,
  )
  gleam(
    root,
    allowed,
    extension <> "other.gleam",
    "@external(erlang, \"persistent_term\", \"get\")\nfn a() -> Nil",
    1,
  )
  // Strings and comments are not bindings or calls.
  gleam(
    root,
    allowed,
    extension <> "text.gleam",
    "import gleam/erlang/process\n// process.named_subject(name)\npub fn a() { \"@external(erlang, \\\"global\\\", \\\"register_name\\\")\" }",
    0,
  )
  // Core modules outside the SDK and extensions are out of scope.
  gleam(
    root,
    allowed,
    "src/albedo/session/names.gleam",
    "import gleam/erlang/process\n@external(erlang, \"global\", \"register_name\")\nfn a() -> Nil\npub fn b(n) { process.named_subject(n) }",
    0,
  )
  // A workspace package's sources are in scope, and its tests are not.
  write(root, package <> "gleam.toml", "name = \"beta\"\n")
  gleam(
    root,
    allowed,
    package <> "src/beta.gleam",
    "import gleam/erlang/process\n@external(erlang, \"persistent_term\", \"put\")\nfn a() -> Nil\npub fn b(n) { process.named_subject(n) }",
    2,
  )
  gleam(
    root,
    allowed,
    package <> "test/beta_test.gleam",
    "@external(erlang, \"persistent_term\", \"erase\")\nfn forget() -> Nil",
    0,
  )
}

fn gleam(
  root: String,
  allowed: List(registrations.Allowed),
  path: String,
  source: String,
  count: Int,
) {
  write(root, path, source)
  let assert Ok(module) = glance.module(source)
  use indexed <- index.scoped(root)
  let errors =
    rule.run_on_module(
      process_registration.rule_with(indexed, allowed),
      module,
      source,
    )
  let assert True = list.length(errors) == count
}

fn erlang_check(root: String) {
  write(root, "extensions/alpha/gleam.toml", "name = \"albedo_ext_alpha\"\n")
  // The SDK is a workspace package, so its natives are read there.
  let sdk = "packages/albedo_sdk/src/albedo_sdk/"
  write(root, "packages/albedo_sdk/gleam.toml", "name = \"albedo_sdk\"\n")
  write(
    root,
    extension <> "calls.erl",
    "-module(calls).
start() ->
    register(owner, self()),
    erlang:whereis(owner),
    unregister(owner),
    global:register_name({?MODULE, gate}, self()),
    persistent_term:put(key, value),
    application:set_env(albedo, key, value),
    'albedo_process@registry':lookup(table, key),
    ets:new(table, [set,
                    named_table]),
    'global':register_name(gate, self()),
    ets:new(table, ['named_table']),
    apply(global, register_name, [gate, self()]),
    erlang:apply('global', 'register_name', [gate, self()]),
    apply(ets, new, [table, [named_table]]),
    gen_server:start({local, ?MODULE}, ?MODULE, [], []),
    gen_server:start_link({global, gate}, ?MODULE, [], []),
    gen_statem:start_link({via, via_module, gate}, ?MODULE, [], []),
    gen_event:start({local, events}),
    supervisor:start_link({'local', sup}, ?MODULE, []),
    apply(gen_server, start_link, [{local, x}, ?MODULE, [], []]),
    'register'(owner, self()),
    [N || N <- registered()],
    Spec = #{id => child, start => {gen_server, start_link, [{local, x}, m, [], []]}},
    ets:lookup(registered, key),
    ets:insert(registered, {key, 1}),
    ets:whereis(registered),
    ets:tab2list(registered),
    pg:join(group, self()),
    sqlight_ffi:exec(\"SELECT 1\", Db).
",
  )
  // proc_lib starts no named process itself; the started process's register
  // call is the registration.
  write(
    root,
    extension <> "proc.erl",
    "-module(proc).
start() -> proc_lib:start_link(?MODULE, init, [self()]).
init(Parent) ->
    register(owner, self()),
    proc_lib:init_ack(Parent, {ok, self()}).
",
  )
  write(
    root,
    extension <> "quiet.erl",
    "-module(quiet).
%% register(owner, self()), global:trans(lock, Fun)
start() ->
    io:format(\"register(~p) persistent_term:get(x)\\\" global:trans(\", [x]),
    'global trans':register_name(x),
    'glob\\\\al':register_name(x),
    '':register(x),
    gen_server:start(?MODULE, [], []),
    gen_server:start_link(?MODULE, [], []),
    supervisor:start_link(?MODULE, []),
    Spec = #{id => {local, child}, start => {gen_server, start_link, [m, [], []]}},
    gen_server:call(registered, ping),
    apply(Module, register_name, [x]),
    apply(global, Function, [x]),
    apply(lists, reverse, [[x]]),
    registered(Plan, Redirect),
    ets:new(table, [set]), named_table,
    C = $%, D = $\", E = $\\\\,
    ets:new(table, [set, private]),
    ets:info(registered),
    'albedo_process@registry_extra':register(x),
    ?MODULE:register(x),
    application:get_all_env(albedo),
    {C, D, E}.
",
  )
  write(
    root,
    sdk <> "reviewed.erl",
    "-module(reviewed).
start() ->
    persistent_term:get(key),
    global:trans(lock, fun() -> ok end).
",
  )
  // Out of scope: daemon natives may register names.
  write(
    root,
    "src/albedo/session/daemon_native.erl",
    "-module(daemon_native).\nstart() -> register(x, self()).\n",
  )
  // A workspace package's natives are in scope; what its build/ holds is not.
  write(root, package <> "gleam.toml", "name = \"beta\"\n")
  write(
    root,
    package <> "src/beta_ffi.erl",
    "-module(beta_ffi).\nstart() -> register(x, self()).\n",
  )
  write(
    root,
    package <> "build/dev/erlang/beta/_gleam_artefacts/beta.erl",
    "-module(beta).\nstart() -> register(x, self()).\n",
  )
  let allowed = [
    Allowed(sdk <> "reviewed.erl", "persistent_term:get", Cache, "test"),
    Allowed(sdk <> "reviewed.erl", "global:trans", Lock, "test"),
    Allowed(sdk <> "reviewed.erl", "persistent_term:put", Cache, "test"),
    Allowed(extension <> "alpha.gleam", "gleam/otp/actor.named", Cache, "test"),
  ]
  let findings = erlang_registrations.check(root, allowed)
  let calls = extension <> "calls.erl"
  let assert True =
    findings
    == [
      Unreviewed(calls, 3, "erlang:register"),
      Unreviewed(calls, 4, "erlang:whereis"),
      Unreviewed(calls, 5, "erlang:unregister"),
      Unreviewed(calls, 6, "global:register_name"),
      Unreviewed(calls, 7, "persistent_term:put"),
      Unreviewed(calls, 8, "application:set_env"),
      Unreviewed(calls, 9, "albedo_process@registry:lookup"),
      Unreviewed(calls, 10, "ets:new"),
      Unreviewed(calls, 12, "global:register_name"),
      Unreviewed(calls, 13, "ets:new"),
      Unreviewed(calls, 14, "global:register_name"),
      Unreviewed(calls, 15, "global:register_name"),
      Unreviewed(calls, 16, "ets:new"),
      Unreviewed(calls, 17, "gen_server:start"),
      Unreviewed(calls, 18, "gen_server:start_link"),
      Unreviewed(calls, 19, "gen_statem:start_link"),
      Unreviewed(calls, 20, "gen_event:start"),
      Unreviewed(calls, 21, "supervisor:start_link"),
      Unreviewed(calls, 22, "gen_server:start_link"),
      Unreviewed(calls, 23, "erlang:register"),
      Unreviewed(calls, 24, "erlang:registered"),
      Unreviewed(calls, 25, "gen_server:start_link"),
      Unreviewed(calls, 26, "ets:lookup"),
      Unreviewed(calls, 27, "ets:insert"),
      Unreviewed(calls, 28, "ets:whereis"),
      Unreviewed(calls, 29, "ets:tab2list"),
      Unreviewed(calls, 30, "pg:join"),
      Unreviewed(calls, 31, "sqlight_ffi:exec"),
      Unreviewed(extension <> "proc.erl", 4, "erlang:register"),
      Unreviewed(package <> "src/beta_ffi.erl", 2, "erlang:register"),
      Stale(Allowed(sdk <> "reviewed.erl", "persistent_term:put", Cache, "test")),
    ]
  let assert True =
    list.all(findings, fn(finding) {
      string.contains(
        erlang_registrations.describe(finding),
        "registrations.gleam",
      )
    })
  // In Erlang syntax, \\a inside a quoted atom evaluates to a, whereas \\\\
  // evaluates to a literal backslash; scan errors return [].
  let assert [#("global:register_name", 1)] =
    erlang_registrations.calls("'glob\\al':register_name(x).")
  let assert [] = erlang_registrations.calls("\"unterminated")
}

fn write(root: String, path: String, source: String) {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
