//// Process-wide registration facilities, and the reviewed uses of them in
//// SDK and extension code (robot-docs/extensions.md, "SDK imports and native
//// bindings"). The SDK and extensions must not find a process, handler, or
//// callback that carries daemon or extension behavior through a registered
//// name, registry key, persistent term, or named table. They receive a
//// capability in a context instead. Caches, single-flight claims,
//// subscriptions, and locks may stay process-wide, and so may the fresh name
//// an opaque handle uses to reach its supervised process.
////
//// Both the `albedo_process_registration` glinter rule and the Erlang source
//// check (`albedo-lint --erlang-registrations`) read this allow-list. Add an
//// entry only after review shows the use hands out no behavior. Fix anything
//// else by passing a capability.

import gleam/list
import gleam/string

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
  /// A fresh name from `process.new_name` that an opaque handle holds, so a
  /// supervised process keeps its address across restarts. The handle is the
  /// application interface. It does not isolate the process: the name is a
  /// registered atom, and any Erlang code can still find it in `registered()`.
  HandleName
}

/// One reviewed use: a call or binding of `target` in the file at `path`.
/// `target` is `module:function` for Erlang calls and bindings, and
/// `gleam/module.function` for Gleam APIs.
pub type Allowed {
  Allowed(path: String, target: String, reason: Reason, why: String)
}

const sdk = "src/albedo/harness/sdk/"

const extensions = "src/albedo/harness/extensions/"

/// Reviewed uses that hand out no daemon or extension behavior.
pub const reviewed = [
  Allowed(
    sdk
    <> "albedo_accounts.erl",
    "albedo_registry:register",
    Cache,
    "rate-limit expiry times for accounts outside creds.json",
  ),
  Allowed(
    sdk
    <> "albedo_accounts.erl",
    "albedo_registry:lookup",
    Cache,
    "rate-limit expiry times for accounts outside creds.json",
  ),
  Allowed(
    sdk
    <> "albedo_credentials.erl",
    "persistent_term:put",
    Cache,
    "names of the files startup migrated, read back by clients",
  ),
  Allowed(
    sdk
    <> "albedo_credentials.erl",
    "persistent_term:get",
    Cache,
    "names of the files startup migrated, read back by clients",
  ),
  Allowed(
    sdk
    <> "once.gleam",
    "albedo_registry:claim",
    SingleFlight,
    "sdk/once claims a key for one worker",
  ),
  Allowed(
    sdk
    <> "once.gleam",
    "albedo_registry:lookup",
    SingleFlight,
    "sdk/once checks whether the claiming worker is alive",
  ),
  Allowed(
    sdk
    <> "once.gleam",
    "albedo_registry:release",
    SingleFlight,
    "sdk/once retires a finished worker's claim",
  ),
  Allowed(
    sdk
    <> "memo.gleam",
    "gleam/otp/actor.named",
    Cache,
    "sdk/memo's entry owner, started under the name albedo_sdk_memo on first use",
  ),
  Allowed(
    sdk
    <> "memo.gleam",
    "gleam/erlang/process.named",
    Cache,
    "sdk/memo checks whether its entry owner has started",
  ),
  Allowed(
    sdk
    <> "memo.gleam",
    "gleam/erlang/process.named_subject",
    Cache,
    "sdk/memo calls its entry owner by name",
  ),
  Allowed(
    sdk
    <> "albedo_model_lists.erl",
    "albedo_registry:register",
    Cache,
    "fetched model lists and their fetch claims",
  ),
  Allowed(
    sdk
    <> "albedo_model_lists.erl",
    "albedo_registry:lookup",
    Cache,
    "fetched model lists and their fetch claims",
  ),
  Allowed(
    sdk
    <> "albedo_model_lists.erl",
    "albedo_registry:forget",
    Cache,
    "drops a model list before a forced refetch",
  ),
  Allowed(
    sdk
    <> "subscriptions.gleam",
    "albedo_registry:register",
    Subscriptions,
    "sdk/subscriptions notifier for one subscriber",
  ),
  Allowed(
    sdk
    <> "subscriptions.gleam",
    "albedo_registry:forget",
    Subscriptions,
    "sdk/subscriptions close and owner-death cleanup",
  ),
  Allowed(
    extensions
    <> "antigravity/albedo_antigravity.erl",
    "erlang:register",
    SingleFlight,
    "one catalog refresh at a time; the name is never looked up",
  ),
  Allowed(
    extensions
    <> "claude/albedo_claude_files.erl",
    "albedo_registry:lookup",
    Cache,
    "upload cache generation references",
  ),
  Allowed(
    extensions
    <> "claude/albedo_claude_files.erl",
    "albedo_registry:register",
    Cache,
    "upload cache generation references",
  ),
  Allowed(
    extensions
    <> "artifacts/albedo_artifacts.erl",
    "persistent_term:get",
    Cache,
    "the page bridge script, read once",
  ),
  Allowed(
    extensions
    <> "artifacts/albedo_artifacts.erl",
    "persistent_term:put",
    Cache,
    "the page bridge script, read once",
  ),
  Allowed(
    extensions
    <> "models/albedo_models.erl",
    "persistent_term:get",
    Cache,
    "parsed models catalog per file revision",
  ),
  Allowed(
    extensions
    <> "models/albedo_models.erl",
    "persistent_term:put",
    Cache,
    "parsed models catalog per file revision",
  ),
  Allowed(
    extensions
    <> "models/albedo_models.erl",
    "persistent_term:erase",
    Cache,
    "drops the parsed catalog after a write",
  ),
  Allowed(
    extensions
    <> "models/albedo_models.erl",
    "global:trans",
    Lock,
    "one caller parses a catalog revision",
  ),
  Allowed(
    extensions
    <> "memory/albedo_memory.erl",
    "global:trans",
    Lock,
    "serializes writes to one memory workspace",
  ),
  Allowed(
    extensions
    <> "discord/manager.gleam",
    "gleam/erlang/process.named",
    HandleName,
    "the manager handle's fresh name, its address across supervisor restarts",
  ),
  Allowed(
    extensions
    <> "discord/manager.gleam",
    "gleam/erlang/process.named_subject",
    HandleName,
    "the manager handle's fresh name, its address across supervisor restarts",
  ),
  Allowed(
    extensions
    <> "discord/manager.gleam",
    "gleam/otp/actor.named",
    HandleName,
    "registers the manager under its handle's fresh name",
  ),
]

/// Every allow-list entry.
pub fn entries() -> List(Allowed) {
  reviewed
}

/// Whether the checks cover a file at this project path.
pub fn in_scope(path: String) -> Bool {
  string.starts_with(path, sdk) || string.starts_with(path, extensions)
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
    "global", _ | "persistent_term", _ | "albedo_registry", _ -> True
    "ets", "new" -> True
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

/// Whether a Gleam API registers or looks up a process name.
pub fn gleam_facility(module: String, function: String) -> Bool {
  case module, function {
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
