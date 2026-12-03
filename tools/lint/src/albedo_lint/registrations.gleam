//// Process-wide registration facilities, and the reviewed uses of them in
//// SDK, extension, and workspace package code (robot-docs/extensions.md,
//// "SDK imports and native bindings"). That code must not find a process,
//// handler, or callback that carries daemon or extension behavior through a
//// registered name, registry key, persistent term, or named table. It
//// receives a capability in a context instead. Caches, single-flight claims,
//// subscriptions, locks, and plain VM-wide settings may stay process-wide,
//// and so may the fresh name an opaque handle uses to reach its supervised
//// process.
////
//// Both the `albedo_process_registration` glinter rule and the Erlang source
//// check (`albedo-lint --erlang-registrations`) read this allow-list. Add an
//// entry only after review shows the use hands out no behavior. Fix anything
//// else by passing a capability.

import albedo_lint/layout
import gleam/list
import gleam/result

/// Why a reviewed use may stay process-wide.
pub type Reason {
  /// Remembers data so later callers skip work.
  Cache
  /// Lets one caller run a job while the others wait or skip.
  SingleFlight
  /// Wakes the processes that subscribed to a key.
  Subscriptions
  /// Serializes callers.
  Lock
  /// A plain value set once for the whole VM, such as a test's timer scale.
  /// It holds data, never a process, a handler, or a callback.
  Setting
  /// A fresh name from `process.new_name` that an opaque handle holds, so a
  /// supervised process keeps its address across restarts. The handle is the
  /// application interface. It does not isolate the process: the name is a
  /// registered atom, and any Erlang code can still find it in `registered()`.
  HandleName
  /// The module that implements a facility these checks flag at each use,
  /// such as `albedo_process/registry` creating the table a caller names. The
  /// use is reviewed where it happens.
  Facility
}

/// One reviewed use: a call or binding of `target` in the file at `path`.
/// `target` is `module:function` for Erlang calls and bindings, and
/// `gleam/module.function` for Gleam APIs.
pub type Allowed {
  Allowed(path: String, target: String, reason: Reason, why: String)
}

const sdk = "packages/albedo_sdk/src/albedo_sdk/"

const discord_manager = "extensions/discord/src/albedo_ext_discord/manager.gleam"

const honcho_worker = "extensions/honcho/src/albedo_ext_honcho/worker.gleam"

const imagegen_calls = "extensions/imagegen/src/albedo_ext_imagegen/calls.gleam"

const photon_manager = "extensions/photon/src/albedo_ext_photon/manager.gleam"

const clock = "packages/albedo_clock/src/albedo_clock.gleam"

const memo = "packages/albedo_process/src/albedo_process/memo.gleam"

const lock = "packages/albedo_process/src/albedo_process/lock.gleam"

const once = "packages/albedo_process/src/albedo_process/once.gleam"

const pinned = "packages/albedo_process/src/albedo_process/pinned.gleam"

const subscriptions =
  "packages/albedo_process/src/albedo_process/subscriptions.gleam"

const registry = "packages/albedo_process/src/albedo_process/registry.gleam"

const process_table =
  "packages/albedo_process/src/albedo_process/internal/table.gleam"

const http_pool = "packages/albedo_http/src/albedo_http/pool.gleam"

/// Reviewed uses that hand out no daemon or extension behavior.
pub const reviewed = [
  Allowed(
    "packages/albedo_sqlite/src/albedo_sqlite/marmot_script.gleam",
    "persistent_term:get",
    Setting,
    "fixed SQL overrides populated once by the isolated schema bootstrap VM",
  ),
  Allowed(
    "apps/albedo/src/albedo/runtime/albedo_runtime_admission.erl",
    "ets:lookup",
    Facility,
    "the admission pool reads its own unnamed ETS table inside a badarg guard",
  ),
  Allowed(
    honcho_worker,
    "gleam/otp/actor.named",
    HandleName,
    "the supervisor restarts the delivery worker under its fresh per-store name",
  ),
  Allowed(
    honcho_worker,
    "gleam/erlang/process.named_subject",
    HandleName,
    "published session callbacks wake the worker after supervisor restarts",
  ),
  Allowed(
    imagegen_calls,
    "gleam/otp/actor.named",
    HandleName,
    "the OneForAll supervisor restarts the imagegen admission gate under its fresh per-admission name",
  ),
  Allowed(
    imagegen_calls,
    "gleam/erlang/process.named_subject",
    HandleName,
    "the Admission handle and factory starter address the supervised gate across restarts",
  ),
  Allowed(
    imagegen_calls,
    "gleam/erlang/process.named",
    HandleName,
    "lease workers and gate_pid observe the gate's live pid to re-acquire session leases after a restart",
  ),
  Allowed(
    photon_manager,
    "gleam/otp/actor.named",
    HandleName,
    "registers the manager under its per-store handle's fresh name",
  ),
  Allowed(
    photon_manager,
    "gleam/erlang/process.named_subject",
    HandleName,
    "the Photon tool route captures the manager handle across supervisor restarts",
  ),
  Allowed(
    sdk
    <> "accounts.gleam",
    "albedo_process/registry.register",
    Cache,
    "rate-limit expiry times for accounts outside creds.json",
  ),
  Allowed(
    sdk
    <> "accounts.gleam",
    "albedo_process/registry.lookup",
    Cache,
    "rate-limit expiry times for accounts outside creds.json",
  ),
  Allowed(
    memo,
    "gleam/otp/actor.named",
    Cache,
    "memo's entry owner, started under the name albedo_process_memo on first use",
  ),
  Allowed(
    memo,
    "gleam/erlang/process.named",
    Cache,
    "memo checks whether its entry owner has started",
  ),
  Allowed(
    memo,
    "gleam/erlang/process.named_subject",
    Cache,
    "memo calls its entry owner by name",
  ),
  Allowed(
    lock,
    "erlang:register",
    Lock,
    "the lock owner registers as albedo_process_lock, so every caller finds the one owner of every key",
  ),
  Allowed(
    lock,
    "erlang:whereis",
    Lock,
    "a caller finds the lock owner, or starts it when there is none",
  ),
  Allowed(
    once,
    "ets:new",
    SingleFlight,
    "the claim table albedo_process_once, which holds the process running each claimed key",
  ),
  Allowed(
    subscriptions,
    "ets:new",
    Subscriptions,
    "the subscription table albedo_process_subscriptions, which holds the notifier that wakes each subscriber",
  ),
  Allowed(
    registry,
    "ets:new",
    Facility,
    "creates the table each registry names; every use of albedo_process/registry is reviewed where it is called",
  ),
  Allowed(
    http_pool,
    "gleam/erlang/process.register",
    Cache,
    "the connection pool registers as albedo_http_pool, so every request reuses one set of kept-alive connections",
  ),
  Allowed(
    http_pool,
    "gleam/erlang/process.named",
    Cache,
    "a request finds the connection pool, or starts it when there is none",
  ),
  Allowed(
    clock,
    "persistent_term:get",
    Setting,
    "every timer reads the VM's test time scale",
  ),
  Allowed(
    clock,
    "persistent_term:put",
    Setting,
    "set_scale gives the VM its test time scale",
  ),
  Allowed(
    clock,
    "persistent_term:erase",
    Setting,
    "set_scale restores real time",
  ),
  Allowed(
    sdk
    <> "model_lists.gleam",
    "albedo_process/registry.register",
    Cache,
    "fetched model lists and their fetch claims",
  ),
  Allowed(
    sdk
    <> "model_lists.gleam",
    "albedo_process/registry.lookup",
    Cache,
    "fetched model lists and their fetch claims",
  ),
  Allowed(
    sdk
    <> "model_lists.gleam",
    "albedo_process/registry.forget",
    Cache,
    "drops a model list before a forced refetch",
  ),
  Allowed(
    sdk
    <> "layered_table.gleam",
    "persistent_term:get",
    Cache,
    "each layered table's merged table and parsed layer files, by revision",
  ),
  Allowed(
    sdk
    <> "layered_table.gleam",
    "persistent_term:put",
    Cache,
    "each layered table's merged table and parsed layer files, by revision",
  ),
  Allowed(
    sdk
    <> "layered_table.gleam",
    "persistent_term:erase",
    Cache,
    "drops a layer file's parse when the file is replaced",
  ),
  Allowed(
    pinned,
    "persistent_term:get",
    Cache,
    "pinned values derived from data, such as a parsed file revision",
  ),
  Allowed(
    pinned,
    "persistent_term:put",
    Cache,
    "pinned values derived from data, such as a parsed file revision",
  ),
  Allowed(
    pinned,
    "persistent_term:erase",
    Cache,
    "pinned drops a value its owner replaced",
  ),
  Allowed(
    discord_manager,
    "gleam/erlang/process.named",
    HandleName,
    "the manager handle's fresh name, its address across supervisor restarts",
  ),
  Allowed(
    discord_manager,
    "gleam/erlang/process.named_subject",
    HandleName,
    "the manager handle's fresh name, its address across supervisor restarts",
  ),
  Allowed(
    sdk
    <> "accounts.gleam",
    "ets:whereis",
    Cache,
    "checks whether the registry ETS table is available before cache reads",
  ),
  Allowed(
    discord_manager,
    "gleam/otp/actor.named",
    HandleName,
    "registers the manager under its handle's fresh name",
  ),
  Allowed(
    subscriptions,
    "ets:insert",
    Subscriptions,
    "inserts subscriber entries into albedo_process_subscriptions",
  ),
  Allowed(
    subscriptions,
    "ets:lookup",
    Subscriptions,
    "looks up subscriber entries in albedo_process_subscriptions",
  ),
  Allowed(
    registry,
    "ets:insert",
    Facility,
    "inserts keyed entries into a registry's named ETS table",
  ),
  Allowed(
    registry,
    "ets:lookup",
    Facility,
    "looks up keyed entries in a registry's named ETS table",
  ),
  Allowed(
    once,
    "ets:lookup",
    SingleFlight,
    "reads active claim entries from albedo_process_once",
  ),
  Allowed(
    process_table,
    "ets:whereis",
    Facility,
    "probes whether a named ETS facility table already exists before create",
  ),
  Allowed(
    sdk
    <> "model_lists.gleam",
    "ets:lookup",
    Cache,
    "looks up cached model lists before launching a refresh",
  ),
]

/// Every allow-list entry.
pub fn entries() -> List(Allowed) {
  reviewed
}

/// Whether the checks cover a file at this project path: the SDK and the
/// extensions, by module path wherever their source lives, and each
/// workspace package's `src/`.
pub fn in_scope(path: String) -> Bool {
  case layout.module_of(path) {
    Ok(module) ->
      layout.is_sdk_module(module)
      || result.is_ok(layout.extension_of(path))
      || {
        case layout.package_of(path) {
          Ok(#("apps/albedo", _)) | Error(Nil) -> False
          Ok(_) -> True
        }
      }
    Error(Nil) -> False
  }
}

/// Whether this use was reviewed.
pub fn allowed(entries: List(Allowed), path: String, target: String) -> Bool {
  list.any(entries, fn(entry) { entry.path == path && entry.target == target })
}

/// Whether an Erlang call or binding to `module:function` reaches a
/// process-wide registration facility. `ets:new` counts only with the
/// `named_table` option, which callers check themselves.
pub fn erlang_facility(module: String, function: String) -> Bool {
  case module, function {
    "erlang", "register" | "erlang", "unregister" | "erlang", "whereis" -> True
    "erlang", "registered" -> True
    "global", _ | "persistent_term", _ | "albedo_process@registry", _ -> True
    "pg", _ | "sqlight_ffi", _ -> True
    "ets", "new"
    | "ets", "lookup"
    | "ets", "insert"
    | "ets", "whereis"
    | "ets", "tab2list"
    -> True
    "application", "get_env" | "application", "set_env" -> True
    "application", "unset_env" -> True
    _, _ -> False
  }
}

/// Whether an Erlang call to `module:function` can start a process under a
/// name. The calls count only when their first argument is a `{local, _}`,
/// `{global, _}`, or `{via, _, _}` name, which callers check themselves. A
/// supervisor child-spec id is not a name.
pub fn erlang_named_start(module: String, function: String) -> Bool {
  case module, function {
    "gen_server", "start"
    | "gen_server", "start_link"
    | "gen_server", "start_monitor"
    | "gen_statem", "start"
    | "gen_statem", "start_link"
    | "gen_statem", "start_monitor"
    | "gen_event", "start"
    | "gen_event", "start_link"
    | "gen_event", "start_monitor"
    | "supervisor", "start_link"
    | "supervisor_bridge", "start_link"
    -> True
    _, _ -> False
  }
}

/// Whether a Gleam API registers or looks up a process name, or keeps or
/// reads a keyed registry entry. Building a registry handle reaches nothing.
pub fn gleam_facility(module: String, function: String) -> Bool {
  case module, function {
    "albedo_process/registry", "new" -> False
    "albedo_process/registry", _ -> True
    "gleam/erlang/process", "register"
    | "gleam/erlang/process", "unregister"
    | "gleam/erlang/process", "named"
    | "gleam/erlang/process", "named_subject"
    -> True
    "gleam/otp/actor", "named"
    | "gleam/otp/factory_supervisor", "named"
    | "gleam/otp/factory_supervisor", "get_by_name"
    -> True
    _, _ -> False
  }
}
