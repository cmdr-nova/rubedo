# Gleam lint

[test/gleam-lint.sh](../test/gleam-lint.sh) runs `albedo-lint`, the project's
glinter wrapper. The default profile in [gleam.toml](../apps/albedo/gleam.toml)
includes `apps/albedo/src/`, `apps/albedo/test/`, and the
[workspace packages](workspace-packages.md) under `packages/` and `extensions/`,
excluding each package's `build/`, and promotes warnings to errors. glinter's
rules apply to packages. The project rules below find code by module path, in
albedo's `src/` and in each package's `src/`, as
[code in workspace packages](#code-in-workspace-packages) describes.
[test/quick.sh](../test/quick.sh) runs it as part of the commit gate.

## Profiles

Run `nix develop -c test/gleam-lint.sh` for the default profile. `--review` and
`--all` select the corresponding files in [test/manual](../test/manual), using a
temporary project linked to the checkout. Those profiles are for inspection, not
the default gate.

## Project rules

[albedo-lint](../tools/lint/src/albedo_lint.gleam) registers project rules in
addition to glinter's rules. The rule implementations cover
[clock access](../tools/lint/src/albedo_lint/rules/clock.gleam), outside
[`albedo_clock`](../packages/albedo_clock/src/albedo_clock.gleam),
[text scalar operations](../tools/lint/src/albedo_lint/rules/text_scalars.gleam),
outside
[`albedo_bytes/scalars`](../packages/albedo_bytes/src/albedo_bytes/scalars.gleam),
[text decisions and token estimates](#text-and-token-rules),
[core imports of extension modules](../tools/lint/src/albedo_lint/rules/core_extension_import.gleam),
[process-wide registrations](#process-wide-registration-checks),
[package bindings](#package-bindings),
[extension storage](#extension-storage-rules), and
[extension capabilities](#extension-capability-rule). Their configured
severities and built-in rules are in `gleam.toml`. See
[test execution](testing.md) for the full gate.

## Code in workspace packages

[`layout`](../tools/lint/src/albedo_lint/layout.gleam) is the one place that
knows where albedo's code lives. A source file under albedo's `src/` or under a
workspace package's `src/` defines the module its path names below that `src/`,
so `packages/albedo_sdk/src/albedo_sdk/capability.gleam` defines
`albedo_sdk/capability`. Tests define no module and are not source. The SDK's
modules are `albedo_sdk` and `albedo_sdk/...`. `layout.is_sdk_module` decides,
and rules ask it rather than match a prefix. An extension is the one a module
path names under `albedo_ext_<dir>`, including its top module, and every source
of the package `albedo_ext_<dir>`, its Erlang included, belongs to `<dir>`. A
shared extension library is one of `layout.libraries`, such as `albedo_lcm`,
with the modules under it. It belongs to no extension, and
`layout.library_tables` names the extension directory that owns its tables. The
extension registry is the module `albedo/composition/extensions`.

Rules, the [lint index](../tools/lint/src/albedo_lint/index.gleam), and the
[capability table](#extension-capability-rule) decide through these functions.
Owners, edges, and scopes are module paths, never file paths, so a module that
moves into a package with its name kept stays covered and keeps its exemptions.
A rename changes a module path, and the step that renames a module updates the
lint's module paths with it. The rule tests in
[package_rules_test.gleam](../tools/lint/test/albedo_lint/package_rules_test.gleam)
write fixtures where the SDK and extensions live: the SDK in its package, and an
extension package under its package module name. They check that each forbidden
core import, binding, registration, raw store use, table, clock read, text cut,
text decision, and token estimate is still refused there, that the real SDK's
capability table loads from the package, and that the index finds the extensions
already in packages, with their tables, constructors and declared capabilities,
in the checkout.
[capability_rules_test.gleam](../tools/lint/test/albedo_lint/capability_rules_test.gleam)
checks an undeclared capability read in an extension package the same way.

The capability table is found by the module path `albedo_sdk/capability`. When
no source defines it, or it declares no capability or no field, and the project
has an extension constructor, the lint stops with an error rather than check
every extension against an empty table. A project with no extension constructor,
such as a fixture for another rule, gets an empty table.

## Memory

glinter lints each module in a process of its own and starts every module's
process at once. Each process gets a copy of the module's syntax tree and of
every rule's closure, one copy per rule, because a copy between Erlang processes
shares no terms. Do not hold the
[lint index](../tools/lint/src/albedo_lint/index.gleam) or another large value
in a rule's closure, since every module's process copies it once for each rule.
The index keeps its facts in `persistent_term`, and a rule holds an `Index`
handle that reads them in place. Build it with `index.scoped`, which releases
the facts when its body returns, and do not keep the handle past that body.
glinter's own syntax-tree copies remain, so the lint's peak memory grows with
the source tree. Measure a change with `/usr/bin/time -v test/gleam-lint.sh`
before and after it.

## Text and token rules

Two rules keep a fact in the type its producer made.

[`albedo_text_decisions`](../tools/lint/src/albedo_lint/rules/text_decisions.gleam)
flags `string.contains`, `starts_with` and `ends_with` on a value named
`reason`, `error`, `message`, `body`, `detail`, `summary`, `notice`,
`explanation`, `failure` or `why`. It also flags a `case` on such a value whose
arms are string literals, and `==` or `!=` against a literal. Fix a finding at
the producer: return a variant, and let the one place that words it spell it. A
module that reads outside text once into types, such as a provider wire or a
SQLite error message, goes in the rule's `edges` with a one-line reason.

[`albedo_token_estimates`](../tools/lint/src/albedo_lint/rules/token_estimates.gleam)
flags a length (`byte_size` or `length`) divided by 3 or 4, and any function
named `estimate_*`, outside
[`albedo_model/size`](../packages/albedo_model/src/albedo_model/size.gleam),
which owns the bytes-per-token figure.

Both rules read albedo's `src/` and each workspace package's `src/`. The owner
and each edge are module paths, and an edge ending in `/` covers the modules
under it.

## Extension boundary review

Run `nix develop -c test/gleam-lint.sh --review` to inspect extension boundary
diagnostics. The review profile is a standalone TOML file copied into a scratch
project, with `src` and `test` linked to the checkout. It does not inherit root
profile settings.

Two rules enforce boundaries the compiler cannot: `albedo_extension_external`
and `albedo_core_extension_import`. Both are errors in the default and review
profiles. The
[SDK import contract](extensions.md#sdk-imports-and-native-bindings) owns the
replacement guidance.

Every extension is a [workspace package](workspace-packages.md). Its standalone
build rejects imports of daemon and host harness modules, which are outside its
dependencies. `test/packages.sh check` refuses dependencies on albedo or another
extension package, and builds with warnings as errors so transitive imports
cannot bypass direct dependency declarations. Shared code lives in a
[shared library](extensions.md#shared-extension-libraries).

`albedo_extension_external` flags an extension's `@external` binding unless the
native belongs to that extension. It refuses OTP and another package's Erlang
modules too. Import the package's Gleam API instead.

`albedo_core_extension_import` checks every module under albedo's own `src/`.
Only the extension registry may import extension modules, and only their top
modules, `albedo_ext_<dir>`. The registry may not import an extension's internal
modules or bind its Erlang modules. Other core modules may do neither. The rule
has no baseline. Fix a finding with a plugin contract or shared code instead of
an exemption. The SDK and other workspace packages cannot declare extension
dependencies, and [`albedo_package_external`](#package-bindings) checks their
native bindings.

The [lint index](../tools/lint/src/albedo_lint/index.gleam) records extension
ownership of Erlang modules, the Erlang modules that live in the daemon, Gleam
source paths, table ownership, declared tables, each extension constructor's
declared capabilities, and the capabilities each extension directory reads with
the extensions each read runs under. Rule tests parse source fixtures and run
the real visitors without a daemon. Run them with
`nix develop -c tools/lint/test.sh`.

The boundary index retains every path with identical source text. A copied test
file cannot hide an extension violation. When multiple extensions share the same
source, the rules check each owner and deduplicate equivalent diagnostics.

## Package bindings

The index discovers projects under `apps/`, `packages/`, and `extensions/`. The
daemon application `apps/albedo` retains its host bindings and remains outside
the package-native binding and package-registration rules. Its core
extension-import checks still apply. Moving the app does not grant those host
bindings to libraries or extensions.

[`albedo_package_external`](../tools/lint/src/albedo_lint/rules/package_external.gleam)
enforces the [package binding rule](workspace-packages.md#dependency-direction).
It is an error in the default profile. It reads every Gleam module in a
workspace package, its tests included. A package's `@external(erlang, ...)` may
name a module of an OTP application, read from the lint's own OTP library
directory, or an `.erl` file in the package's own `src/`, while its tests may
also bind its `test/` ones. A Hex dependency's Erlang module is allowed only
when the rule's `hex_natives` list names it with its reason, and the package
names that Hex package in its own `gleam.toml`, under `[dev-dependencies]` for a
test. The list holds `gleam_stdlib`'s FFI module, `esqlite3`, the driver under
sqlight, and `yamerl_constr` and `yamerl_parser`, the YAML parser and tokenizer
the SDK reads frontmatter with. A compiled Gleam module name such as
`albedo_process@registry` is always refused, since an import does the same
through the compiler's dependency check. The rule reads only `@external`
attributes, so it does not see the `ets:new` that `albedo_process/registry`
keeps as a reviewed `Facility` registration, because that is OTP and passes.

The rule is separate from `albedo_extension_external`, which also applies to an
extension package and refuses OTP too.

## Extension storage rules

Two rules enforce the
[extension storage contract](extensions.md#extension-storage). Both are errors
in the default profile, and the raw store rule is an error in the review
profile.

[`albedo_extension_raw_store`](../tools/lint/src/albedo_lint/rules/extension_raw_store.gleam)
reads extension modules and the modules of the shared libraries
(`layout.libraries`). It flags an import of `albedo_sdk/store`. It also flags
the host-only functions of `albedo_sdk/storage`: `new`, `host`, `grant`,
`declare`, `bind`, `ledger`, which returns the shared store, and `core`, which
returns the operations over core's tables. The rule's
[`host_readers` list](../tools/lint/src/albedo_lint/rules/extension_raw_store.gleam)
identifies readers that access session data through a raw connection. SDK
readers of core tables take the scoped handle. No capability check covers a
connection. It finds them all qualified under any alias, imported unqualified,
or referenced as a value. It flags `owned_by` from that module outside a shared
library, the only code that declares the owner of its tables
([shared library tables](extensions.md#shared-library-tables)).

[`albedo_table_ownership`](../tools/lint/src/albedo_lint/rules/table_ownership.gleam)
reads string literals in `src/`. It flags SQL that names a table another
extension creates, for any module outside that extension. In an extension
module, it also flags each named table that the extension does not declare. It
reads the declaration from every `pub const tables` list of string literals in a
module under the extension's directory, through the
[lint index](../tools/lint/src/albedo_lint/index.gleam). A shared library's SQL,
`CREATE TABLE` statements and `tables` count as the extension directory's that
`layout.library_tables` names for it, so its owning extension's own SQL may name
those tables and another extension's may not. A library that owns no tables may
name none, and a library's tables are never core tables. Identical files share
one source, so the rule checks that source once for each path and reports a
shared finding once.

A core table is not one the extension declares, so the rule flags extension SQL
that names one, to read it or to write it. Read a core table through a typed
core or SDK operation that takes the extension's handle
([extension storage](extensions.md#extension-storage)).

SQL in an SDK module names no core table either. A core table is one a
`CREATE TABLE` or `CREATE VIRTUAL TABLE` makes in first-party source outside the
SDK and every extension (a table only a test creates is not one). The rule finds
SDK modules by module path (`layout.sdk`), so the check follows them into a
workspace package. The SDK reaches core's tables through the operations core
injects ([core table operations](extensions.md#core-table-operations)). Its own
tables, such as `session_extensions` and `breaking_migrations`, stay open to it.

`tables` lists only tables the extension creates, so declaring a core table
there cannot make extension SQL name it. The rule flags each `tables` entry that
no `CREATE TABLE` in a module under the extension's directory makes. Extensions
that share a directory share its created tables. The rule's `adopted` list
allows `links` to declare `workspace_links`, whose schema core
[`sdk/links`](../packages/albedo_sdk/src/albedo_sdk/links.gleam) owns because
core reads link groups for memory and work, while the links extension
initialises the table and is its only writer. Rolling may drop the historical
`rolling_compaction_observation` table from older homes. The rule allows only
that drop, and the table stays out of Rolling's `tables` declaration.

A [SQL tokenizer](../tools/lint/src/albedo_lint/sql.gleam) reads the text. It
skips `--` and `/* */` comments. It reads `"quoted"`, `` `backtick` ``, and
`[bracketed]` identifiers, and compares names without case. SQLite reads a
`'single-quoted'` string where a table name belongs as that name, so the
tokenizer does too, and anywhere else a string literal is text. A string, or a
chain of strings joined with `<>`, counts as SQL when its first token is
`SELECT`, `INSERT`, `UPDATE`, `DELETE`, `CREATE`, `ALTER`, `DROP`, `WITH`,
`REPLACE`, or `PRAGMA`. A table is the name after `FROM`, `JOIN`, `INTO`,
`UPDATE`, or `TABLE`, past `OR <conflict>` and `IF [NOT] EXISTS`. Each source of
a comma-separated `FROM` list counts, past its alias or table-valued function
arguments. A schema-qualified name such as `main.items` names `items`. A
statement writes the table after `INTO`, after `UPDATE`, after `DELETE FROM`,
and after `TABLE` in `CREATE`, `ALTER`, or `DROP`. It reads every other source,
including a `FROM` list, a `JOIN`, a subquery, and an `EXISTS`.
`IS [NOT] DISTINCT FROM` compares values and names no table. A foreign key names
a table without using it, so a `REFERENCES` target needs no declaration. An
unqualified name that a statement reads is not a table when that statement's
`WITH` clause defines it, as `name AS (` or `name(columns) AS (`. A write target
or a schema-qualified name is always a table. The declaration check does not
read a fragment that does not start like a statement. The check for another
extension's created table reads each string literal on its own, fragments
included. Neither reads a computed table name or the table after `ON` in a
trigger or index.

The `albedo_runtime_marmot` rule rejects embedded SQL and raw SQLite execution
references in first-party runtime modules. Generated modules, test fixtures,
tooling, and the shared execution implementation are outside its scope.

The lint checks owner-local SQL source files directly, even before generation.
Neither rule has a baseline: every extension module is checked. Fix a finding in
the code rather than exempting it. The rule tests in
[storage_rules_test.gleam](../tools/lint/test/albedo_lint/storage_rules_test.gleam)
parse fixtures for both rules.

## Extension capability rule

[`albedo_extension_capability`](../tools/lint/src/albedo_lint/rules/extension_capability.gleam)
enforces the [capability declaration](extensions.md#extension-capabilities). It
is an error in the default and review profiles. It reads every extension module,
by module path wherever its source lives. The
[lint index](../tools/lint/src/albedo_lint/index.gleam) collects each
directory's `extension.Extension` constructors and the capability constants
their `uses:` arguments name. A capability constant is a list whose elements are
capability constructors, qualified or imported unqualified. A `uses:` argument
must be `[]` or a reference to such a constant in the same directory, written
bare, as the `uses:` shorthand, or as `module.name`. A bare name the enclosing
function binds anywhere, as a parameter or in a pattern, is not the constant.

[`extension_uses.gleam`](../tools/lint/src/albedo_lint/extension_uses.gleam)
decides which extensions each read runs under. The host gates each `Extension`
value by its own `uses`, so a read must be declared by every extension whose
plugins can run it. Within the module that writes a constructor, the rule builds
a call graph of the module's functions and constants. A reference is an edge
whether it is a call, a capture, or a function passed as a value, such as
`extension.OwnedManagedPlugin(prepare_editor)`. Each constructor roots the graph
at the function that writes it. Each public definition another module of the
directory references is also a root, because that module may run it under
another extension. A function reachable from one constructor's root and from no
other root runs only under that extension, and its reads must be in that
extension's declaration. Every other read is shared and needs every extension in
the directory to declare it: reads in modules that build no extension, in
functions several constructors reach, in functions only a wrapper such as
`extension.Extension(..bundled, plugins: ...)` reaches, and in public functions
another module of the directory references. Treating them as shared is
conservative: the lint may ask for a declaration the extension does not need,
but never accepts a read the host would deny. The directory's top module,
`albedo_ext_<dir>`, only hands its constructors to the registry, so like the
registry's, its references make no root. A local binding that shadows a module
function still counts as an edge. An extra edge only makes a function reachable
from more roots, which shares its reads, so it never hides an extension that
runs the function.

Moving plugins from one `Extension` value to another runs them under the other
value's `uses`, which the call graph cannot follow. A directory with a record
update of an `Extension`, an `Extension` pattern, or a `.plugins` or
`.initialise` field access therefore shares every read. That keeps a wrapper
such as `extension.Extension(..bundled, plugins: [..., ..bundled.plugins])`
passing in a directory whose extensions declare the same capabilities. The
[extension registry](../apps/albedo/src/albedo/composition/extensions.gleam)
must not move plugins at all: the rule flags each move there.

Code another extension directory reaches, such as a callback another extension
installs, runs under the installing extension's `uses`, not under this
directory's. The index starts from every definition a module outside the
directory references, other than the registry, which only calls constructors,
and follows references within the module and to other extension modules. A
capability read in code reached this way is a finding, whatever the directory
declares. Such code takes what it needs as a parameter instead of reading a host
capability. A shared library runs under whichever extension calls it, so every
capability read in a library module is a finding too, apart from an optional
history read through a handle that may be bound to the session it reads.

[`capabilities.gleam`](../tools/lint/src/albedo_lint/capabilities.gleam) finds
the reads.
[`capability_table.gleam`](../tools/lint/src/albedo_lint/capability_table.gleam)
reads what the rule knows about the SDK from the SDK's source, so the rule and
the host gate read one table. It parses
[`sdk/capability`](../packages/albedo_sdk/src/albedo_sdk/capability.gleam) for
the `Capability` constructors and the `fields`, `functions`, and
`session_functions` constants. It parses every SDK module, each module outside
the SDK that defines a type a public SDK argument names, and each context's
module. The SDK names no core module, so the second set holds only workspace
packages' modules. It finds each by module path, wherever its source lives, and
[stops the lint](#code-in-workspace-packages) when the capabilities are missing.
The context types are the types `fields` names, such as `host.Context`,
`extension.Daemon`, and `transfer.BindingsContext`, resolved to the module that
defines each, together with `storage.Storage` and every public record among
those modules with a field that holds one, such as `hook.Context`,
`command.Invocation`, and `compaction.Context`. A context without a capability
field is still a context, so a field added to it later is gated where its
callbacks already are. A public constructor or function argument whose type is a
function, or an `Option` of one, taking a context first is a callback position.
One whose type is a list of `#(namespace, handler)` tuples, whose handler takes
a context first, is a route list. Type aliases, such as `host.Route`, are
expanded, and a public alias for one route tuple marks a function that returns
routes. A generic SDK type an argument instantiates has its type parameters
bound, so the fields of `command.Command`, which `CommandPlugin` instantiates
with `command.Invocation`, are callback positions receiving it. A new plugin
variant or SDK function with a context callback is covered without editing the
lint. The rule tests load the real SDK and fail when an argument passes a
context to a function in a shape the table cannot follow, such as a context that
is not the first parameter, directly or through a generic type's bound
parameter. An optional callback written `Some(fn(context, ..) { .. })` binds its
first parameter as a bare one does. A read is a field access on a variable known
to hold one of those contexts, a record pattern of one that names a capability
field, or a reference to a `functions` or `session_functions` entry, called,
captured, or passed as a value, under any module alias or imported unqualified.
A `session_functions` read may read the session its handle is bound to, so it is
optional: it uses a declaration, but its absence is a finding only when the
call's first argument is the `storage` field of a variable holding a context
whose type has no `session` field. The table lists those contexts as
`sessionless`, read from the context types.

Some `session_functions` entries name a field of an SDK record the host builds,
not a function, such as the `input.Inbox` field `waiting` or the `mail.Letters`
field `open_json`. The table finds them as `held` fields of `holders`, the
public SDK types that declare a field of that name in a module with no public
function of that name. It also lists, as `context_holders`, the context fields
that hold one, such as `extension.Daemon.inbox`. A read of such a field counts
like a `session_functions` call. It is a field access on a variable annotated
with the holder type, on a variable bound to the context's field, or through the
context itself, as in `daemon.inbox.waiting`, called or passed as a value. A
`command.StateOp` constructor that `session_functions` lists is a required read
in a module that reaches the `session_state` of a sessionless context in any
way: a field access, a call, a `let` binding, a record pattern, or passing it
on. That context serves a session the service's handle is not bound to. The rule
does not follow values to the `state` call. It counts every listed constructor
the module names, in a function or a constant, as in
`daemon.session_state(id).state(command.QueueDrop(ids))`, or a state bound with
`let` that runs an operation kept in a module constant. A constant's reads
belong to the extensions that reach it, as a function's do. An operation built
in another module and passed in is not visible to the rule, and neither is a
call made inside an SDK helper, such as `notice.withdraw`. The host still
refuses both at run time.

A lint has no types, so a variable holds a context when:

- a function parameter, anonymous function parameter, `let`, or `use` binding
  annotates it with a context type, under any module alias or imported
  unqualified
- a `let` binds it to a variable that holds one
- it is the unannotated first parameter of an anonymous function passed at a
  callback position, such as `extension.Service`'s and `service.json`'s
  `handle`, `StartupPlugin`, `OwnedManagedPlugin`, `StartedOwnedManaged`,
  `Extension`'s `initialise`, and a `transfer.Adapter` record's `bindings` (a
  labelled argument matches by label, and an unlabelled one by position)
- it is the unannotated first parameter of an anonymous function in a
  `#("namespace", fn(...))` tuple where host routes belong: a route list, such
  as the `routes` argument of `ToolPlugin`, `StartedTool`, `extension.Managed`,
  or `rpc.handle`, or the body of a function annotated to return a route alias
  such as `host.Route`, or a list of one. The same tuple anywhere else is not a
  route.

A later binding of the same name, including a `case` pattern, stops it holding
the context. A field of the same name on another record is not a read. A context
stored in another record, or reached through a variable the rule cannot type,
escapes the rule, though the host gate still denies the capability at run time.

The rule flags each read whose capability an extension that may run it does not
declare, a capability an extension declares when no read attributed to it and no
shared read uses it, a declared name that is not a capability, and a capability
constant no constructor passes. It also flags a `uses:` argument other than `[]`
or a capability constant in the directory, and a record update of an `Extension`
that sets `uses`, a read in code another extension directory reaches, and a
plugin move in the extension registry. A read in a directory with no constructor
is a finding too. It has no baseline. The rule tests also check that the real
SDK table parses, names every capability, resolves every context, and covers
every context callback. The rule tests in
[capability_rules_test.gleam](../tools/lint/test/albedo_lint/capability_rules_test.gleam)
parse fixtures for each case.

## Process-wide registration checks

Two checks enforce the
[process-wide registration rule](extensions.md#sdk-imports-and-native-bindings)
for the SDK's and the extensions' modules wherever their source lives, and for
each workspace package's `src/`. A package's tests and its `build/` are out of
scope. Allow-list entries name files by path, so a step that moves a file with
an entry updates the entry. Both read one
[allow-list](../tools/lint/src/albedo_lint/registrations.gleam), which also
defines the facilities they match.

The
[`albedo_process_registration`](../tools/lint/src/albedo_lint/rules/process_registration.gleam)
rule reads Gleam modules. It flags `@external(erlang, M, F)` bindings to
`erlang` `register`, `unregister`, `whereis`, and `registered`, any `global`,
`persistent_term`, or `albedo_process@registry` function, `ets:new`, and
`application` `get_env`, `set_env`, and `unset_env`. It also flags bindings to
the OTP starts that accept a name: `start`, `start_link`, and `start_monitor` in
`gen_server`, `gen_statem`, and `gen_event`, and `start_link` in `supervisor`
and `supervisor_bridge`. A binding cannot show its arguments, so every `ets:new`
and OTP start binding counts. The rule also flags `register`, `unregister`,
`named`, and `named_subject` from `gleam/erlang/process`, `named` from
`gleam/otp/actor`, and `named` and `get_by_name` from
`gleam/otp/factory_supervisor`. It flags every function of
[`albedo_process/registry`](../packages/albedo_process/src/albedo_process/registry.gleam)
except `new`, which only builds a handle. It resolves import aliases and
unqualified imports. It is an error in the default and review profiles.

The
[Erlang registration check](../tools/lint/src/albedo_lint/erlang_registrations.gleam)
reads `.erl` and `.hrl` files.
`albedo-lint --erlang-registrations --project DIR` runs it, and
[test/gleam-lint.sh](../test/gleam-lint.sh) runs it against the checkout before
glinter in every profile. It tokenizes sources with OTP's `erl_scan`, so
comments, strings, and character literals scan as non-atom tokens and quoted
atoms such as `'global'` read as their atom names. It then matches the same
`M:F` calls, bare `register(`, `unregister(`, and `whereis(` calls, and bare
`registered()`. `ets:new` counts only when `named_table` appears in its argument
list. An OTP start counts only when its first argument is a `{local, _}`,
`{global, _}`, or `{via, _, _}` name, so a supervisor child-spec id is not a
registration. A process started through `proc_lib` registers itself with
`register`, which the check matches. `apply(M, F, Args)`,
`erlang:apply(M, F, Args)`, and an `{M, F, [Args]}` tuple such as a child spec's
start count as the call they name when `M` and `F` are literal atoms. A macro or
variable that hides the module, the function, the name, or the option is not
matched. The check also fails on an `.erl` or `.hrl` allow-list entry that
matches no call, so delete an entry with the use it covered.

Each allow-list entry names a file, a target, a reason, and a short note. A
target is `module:function` for Erlang and `gleam/module.function` for Gleam
APIs. Use the reasons `Cache`, `SingleFlight`, `Subscriptions`, `Lock`,
`Setting`, `HandleName`, or `Facility`. `Facility` covers the module that
implements a facility these checks flag at each use, such as the `ets:new` in
`albedo_process/registry` that creates the table its caller names. Each use is
reviewed where it happens. `Setting` covers a plain value set once for the whole
VM, such as the timer scale
[`albedo_clock.set_scale`](../packages/albedo_clock/src/albedo_clock.gleam)
keeps in a persistent term. `HandleName` covers a fresh name from
`process.new_name` that an opaque handle holds, so a supervised process keeps
the same address across restarts. The handle is the application interface, not
enforced isolation. The actor still registers the name, so any Erlang code can
find the process in `registered()`. Do not allow a registered name, registry
key, or persistent term that finds a process, handler, or callback carrying
behavior. Do not find a process by enumerating registered names. Pass a
capability or opaque handle in a context instead. Test probes under `test/` are
outside these checks and may enumerate names to inspect a running daemon. The
rule tests in
[process_registration_test.gleam](../tools/lint/test/albedo_lint/process_registration_test.gleam)
run both checks on fixtures.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
- [Workspace packages](workspace-packages.md)
