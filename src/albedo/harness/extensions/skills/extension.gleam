//// Progressive Agent Skills extension.
////
//// Each opened runtime session gets one immutable metadata snapshot. That same
//// snapshot drives prompt context, Python RPC, session commands, and user slash
//// activation: every cataloged skill contributes its slash command to the
//// unified command catalog, where a user invocation submits the activation as
//// one turn and a model invocation returns it as data.

import albedo/harness/extensions/skills/loads
import albedo/harness/extensions/skills/rpc
import albedo/harness/extensions/skills/service
import albedo/harness/extensions/skills/transfer
import albedo/harness/project_files
import albedo/harness/sdk/capabilities
import albedo/harness/sdk/command
import albedo/harness/sdk/extension as harness_extension
import albedo/harness/sdk/host
import albedo/harness/sdk/service as http_service
import albedo/harness/sdk/settings
import albedo/harness/sdk/skills/catalog
import albedo/harness/sdk/storage
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// Reads the user's home when a session composes, so the declaration holds no
/// environment value.
pub fn extension() -> harness_extension.Extension {
  extension_with(catalog.native_home)
}

/// Explicit home keeps integration tests and embedders isolated.
pub fn extension_at(home: String) -> harness_extension.Extension {
  extension_with(fn() { home })
}

fn extension_with(home: fn() -> String) -> harness_extension.Extension {
  harness_extension.Extension(
    "skills",
    "Discover Agent Skills metadata and activate selected instructions or resources on demand.",
    ["commands"],
    [
      harness_extension.TransferPlugin(transfer.adapter()),
      harness_extension.GlancePlugin(service.sidebar, service.resource_url),
      harness_extension.ServicePlugin(http_service.json(
        65_536,
        service.dispatch,
      )),
      harness_extension.CleanPlugin(fn(db, session) {
        storage.forget_session(db, ["skill_loads"], session)
      }),
      // Static, so a spare can preimport the module before any session
      // prepares: a failed preparation leaves the whole extension out.
      harness_extension.ToolPlugin(instructions, [], ["skills"], []),
      harness_extension.ManagedPlugin(fn(preparation) {
        prepare(
          home,
          preparation.storage,
          preparation.session,
          preparation.workspace,
        )
      }),
    ],
    harness_extension.storage_initialise(loads.initialise),
    tables: loads.tables,
    uses: [],
  )
}

fn prepare(
  home: fn() -> String,
  handle: storage.Storage,
  session: String,
  workspace: String,
) -> Result(harness_extension.Managed, String) {
  use discovered <- result.try(catalog.scan_at(
    workspace,
    home(),
    catalog.native_builtin(),
    readable: project_files.readable,
  ))
  use preferences <- result.try(
    capabilities.load(settings.home(), case discovered.skills {
      [] -> None
      _ -> Some(#(handle, session))
    }),
  )
  use names <- result.try(
    list.try_fold(discovered.skills, [], fn(acc, skill) {
      use enabled <- result.try(capabilities.enabled(
        preferences,
        capabilities.Skills,
        skill.name,
      ))
      Ok(case enabled {
        True -> [skill.name, ..acc]
        False -> acc
      })
    }),
  )
  let snapshot = catalog.only(discovered, names)
  // Routes and commands record loads through the handle their context
  // carries, not one they capture: the composition is copied into each
  // process that holds it, and every closure copies what it captures. A
  // captured handle cost about 16 KB per idle session (idle_session_beam).
  Ok(
    harness_extension.Managed(
      ..harness_extension.empty(),
      context: catalog.context(snapshot),
      routes: [
        #("skills", fn(context: host.Context, method, args) {
          let loaded = fn(load) {
            record(context.storage, context.session, load)
          }
          rpc.handle(snapshot, loaded, method, args)
        }),
      ],
      commands: list.map(catalog.commands(snapshot), skill_command(snapshot, _)),
    ),
  )
}

/// A load that cannot be noted still loads: the model and the user get the
/// skill either way, and only the session's list of loads misses it.
fn record(handle: storage.Storage, session: String, load: catalog.Load) -> Nil {
  case loads.record(handle, session, load) {
    Ok(Nil) | Error(_) -> Nil
  }
}

/// `record` through the handle the host put in a command's invocation.
fn noted(invocation: command.Invocation) -> fn(catalog.Load) -> Nil {
  fn(load) { record(invocation.storage, invocation.session, load) }
}

const instructions =
  "Agent Skills are task guidelines and domain conventions, listed with their descriptions in <available_skills>. When one matches the task, read it before implementing: await skills.read(name, resource=\"SKILL.md\", offset=0, limit=16384) returns one bounded page as a record (page.content, page.next_offset, page.truncated; page[\"content\"] works too), and await commands.<method>() activates it, returning its instructions as data without submitting a turn. await skills.resources(name) returns a record whose .resources lists bundled resource names. Failures raise SkillsError. Reading or activating a skill never runs its scripts, imports its modules, fetches links, or grants tools; allowed-tools metadata is descriptive only. A user may run a skill's slash command, which submits the activation as one user turn."

/// One cataloged skill as a session command: both callers resolve the same
/// activation, and only the delivery differs.
fn skill_command(
  snapshot: catalog.Catalog,
  entry: catalog.Command,
) -> command.Command(command.Invocation) {
  // Only this skill, captured once per closure: the command is copied into
  // every process that holds the composition, and a copy does not keep what
  // its closures share, so a closure holding another closure pays twice.
  let own = catalog.Catalog(catalog.only(snapshot, [entry.name]).skills, [])
  command.Command(
    entry.command,
    entry.description,
    command.skill_arguments(),
    True,
    True,
    False,
    Some(fn(context, arguments) {
      activate(own, noted(context), entry, arguments)
    }),
    fn(context, caller, args) {
      let loaded = noted(context)
      let arguments = dict.get(args, "arguments") |> result.unwrap("")
      case caller {
        command.UserCall -> {
          use activation <- result.try(activate(own, loaded, entry, arguments))
          Ok(command.Turn(
            catalog.activation_display(activation),
            catalog.activation_prompt(activation),
            Some(catalog.activation_loaded(activation)),
          ))
        }
        command.ModelCall -> {
          use activation <- result.try(catalog.activate(
            own,
            entry.name,
            arguments,
          ))
          loaded(catalog.activation_loaded(activation))
          Ok(command.Data(rpc.activation_json(activation)))
        }
      }
    },
  )
}

/// A user's activation, from a slash command or a mention in a message.
fn activate(
  own: catalog.Catalog,
  loaded: fn(catalog.Load) -> Nil,
  entry: catalog.Command,
  arguments: String,
) -> Result(catalog.Activation, String) {
  use activation <- result.try(catalog.activate(
    own,
    entry.name,
    string.trim(arguments),
  ))
  loaded(catalog.activation_loaded(activation))
  Ok(activation)
}
