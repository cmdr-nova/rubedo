//// What the runtime reports about a session's composition without preparing
//// it: the discovery inventory, the desired selection and its revision, and
//// the observation an HTTP caller or the session actor reads.

import albedo/composition/capability_catalog
import albedo/composition/composition
import albedo/composition/selection
import albedo/runtime/catalog as session_catalog
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/settings
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn composition_inventory(
  state: runtime_state.State,
) -> session_catalog.Inventory {
  let installed = shared.read(state.installed)
  session_catalog.Inventory(
    state.ledger,
    installed.base,
    installed.extensions,
    installed.quarantined,
    installed.default_enabled,
    installed.followers,
    installed.peers,
  )
}

/// The bases an observation of one session may reuse: its own desired
/// discovery and the basis its loaded composition was prepared on, never
/// another session's or the runtime cache.
pub fn bases_for(
  state: runtime_state.State,
  id: String,
) -> List(runtime_state.Desired) {
  list.filter_map(
    [
      dict.get(state.desired, id) |> option.from_result,
      dict.get(state.compositions, id)
        |> option.from_result
        |> option.then(fn(cached) { cached.basis }),
    ],
    option.to_result(_, Nil),
  )
}

/// One observation worker's reading: what it discovered, rechecked after
/// plugin observation so inputs that changed under it are reported as such,
/// and the answer for `reply`'s kind.
pub fn observe(
  inventory: session_catalog.Inventory,
  retained: List(runtime_state.Desired),
  cached: Option(runtime_state.Cached),
  home: String,
  id: String,
  reply: runtime_state.ObservationReply,
) -> #(
  Result(runtime_state.Desired, session_catalog.Failure),
  runtime_state.ObservationResult,
) {
  let discovered =
    albedo_protect.attempt(fn() {
      case reply {
        runtime_state.CompositionReply(_) ->
          retained_desired(inventory, retained, home, id)
        runtime_state.CatalogReply(_) -> desired(inventory, retained, home, id)
      }
    })
    |> result.map_error(session_catalog.Failed)
    |> result.flatten
  let observed = case reply {
    runtime_state.CompositionReply(_) ->
      runtime_state.CompositionResult({
        use value <- result.try(discovered)
        albedo_protect.attempt(fn() {
          observe_composition_value(inventory, cached, value.snapshot, id)
        })
        |> result.flatten
        |> result.map_error(session_catalog.Failed)
      })
    runtime_state.CatalogReply(_) ->
      runtime_state.CatalogResult(catalog_observation(discovered, cached))
  }
  let discovered = verify_observed_basis(discovered, inventory, home, id, reply)
  #(discovered, observed)
}

fn catalog_observation(
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
  cached: Option(runtime_state.Cached),
) -> Result(runtime_state.CatalogObservation, session_catalog.Failure) {
  use _ <- result.try(case discovered {
    Error(session_catalog.SessionMissing) ->
      Error(session_catalog.SessionMissing)
    _ -> Ok(Nil)
  })
  Ok(runtime_state.CatalogObservation(
    result.map(discovered, fn(value) { value.snapshot }),
    option.then(cached, fn(value) { value.loaded_revision }),
    option.map(cached, fn(value) {
      composition.command_entries(value.composition)
    })
      |> option.unwrap([]),
    option.map(cached, fn(value) {
      composition.client_commands(value.composition)
    })
      |> option.unwrap([]),
  ))
}

fn verify_observed_basis(
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
  inventory: session_catalog.Inventory,
  home: String,
  id: String,
  reply: runtime_state.ObservationReply,
) -> Result(runtime_state.Desired, session_catalog.Failure) {
  albedo_protect.attempt(fn() {
    use value <- result.try(discovered)
    use unchanged <- result.try(case reply {
      runtime_state.CompositionReply(_) ->
        session_catalog.saved_key(home, inventory, id)
        |> result.map(fn(saved) { saved == value.saved })
      runtime_state.CatalogReply(_) ->
        session_catalog.inputs(home, inventory, id)
        |> result.map(fn(after) { after.key == value.inputs })
    })
    case unchanged {
      True -> Ok(value)
      False -> Error(session_catalog.Superseded(session_catalog.Observation))
    }
  })
  |> result.map_error(session_catalog.Failed)
  |> result.flatten
}

/// Trusted embeddings may prepare kernels without a daemon session row. They
/// have no saved discovery basis; daemon sessions retain the real basis used
/// for preparation instead of substituting a later desired revision.
pub fn composition_basis(
  inventory: session_catalog.Inventory,
  id: String,
  retained: List(runtime_state.Desired),
) -> Result(Option(runtime_state.Desired), String) {
  let home = settings.home()
  case session_catalog.inputs(home, inventory, id) {
    Ok(inputs) ->
      resolve_composition_basis(home, inventory, id, retained, inputs)
      |> result.map(Some)
    Error(session_catalog.SessionMissing) -> Ok(None)
    Error(failure) -> Error(session_catalog.failure_text(failure))
  }
}

fn resolve_composition_basis(
  home: String,
  inventory: session_catalog.Inventory,
  id: String,
  retained: List(runtime_state.Desired),
  inputs: session_catalog.Inputs,
) -> Result(runtime_state.Desired, String) {
  case list.find(retained, fn(value) { value.inputs == inputs.key }) {
    Ok(observation) -> Ok(observation)
    Error(_) -> {
      use snapshot <- result.try(
        session_catalog.inspect_with(home, inventory, id, inputs)
        |> result.map_error(session_catalog.failure_text),
      )
      use after <- result.try(
        session_catalog.inputs(home, inventory, id)
        |> result.map_error(session_catalog.failure_text),
      )
      case after.key == inputs.key {
        True -> Ok(runtime_state.Desired(inputs.key, inputs.saved, snapshot))
        False -> Error("composition inputs changed during preparation")
      }
    }
  }
}

/// Reuse actual discovery facts while their content and saved choices match.
/// Equivalent sessions can share the immutable snapshot; each lifetime owns
/// its retained reference and teardown removes that reference.
fn desired(
  inventory: session_catalog.Inventory,
  retained: List(runtime_state.Desired),
  home: String,
  id: String,
) -> Result(runtime_state.Desired, session_catalog.Failure) {
  use inputs <- result.try(session_catalog.inputs(home, inventory, id))
  case list.find(retained, fn(value) { value.inputs == inputs.key }) {
    Ok(value) -> Ok(value)
    Error(_) -> {
      use snapshot <- result.try(session_catalog.inspect_with(
        home,
        inventory,
        id,
        inputs,
      ))
      use after <- result.try(session_catalog.inputs(home, inventory, id))
      case after.key == inputs.key {
        True -> Ok(runtime_state.Desired(inputs.key, inputs.saved, snapshot))
        False -> Error(session_catalog.Superseded(session_catalog.Discovery))
      }
    }
  }
}

/// The retained discovery while the saved choices and settings still match.
/// Skill, instruction, and MCP files are walked again only on a miss; changes
/// on disk reach a session through a reload.
fn retained_desired(
  inventory: session_catalog.Inventory,
  retained: List(runtime_state.Desired),
  home: String,
  id: String,
) -> Result(runtime_state.Desired, session_catalog.Failure) {
  use saved <- result.try(session_catalog.saved_key(home, inventory, id))
  case list.find(retained, fn(value) { value.saved == saved }) {
    Ok(value) -> Ok(value)
    Error(_) -> desired(inventory, retained, home, id)
  }
}

fn observe_composition_value(
  inventory: session_catalog.Inventory,
  cached: Option(runtime_state.Cached),
  discovery: session_catalog.Snapshot,
  id: String,
) -> Result(runtime_state.CompositionObservation, String) {
  let desired_revision =
    session_catalog.composition_revision(
      discovery,
      discovery.candidates
        |> list.filter(fn(candidate) {
          candidate.kind == capability_catalog.Extension
          && candidate.effective_enabled
        })
        |> list.map(fn(candidate) { candidate.id }),
    )
  let loaded = option.then(cached, fn(value) { value.loaded_revision })
  let availability = extension_availability(cached, discovery)
  let dependencies =
    inventory.installed
    |> list.map(fn(item) { #(item.name, item.requires) })
    |> dict.from_list
  let quarantine = observed_quarantine(inventory, cached)
  use glances <- result.try(case cached {
    None -> Ok([])
    Some(cached) ->
      selection.glances(cached.composition, inventory.ledger, id, cached.cwd)
  })
  Ok(runtime_state.CompositionObservation(
    discovery,
    desired_revision,
    loaded,
    case loaded {
      None -> False
      Some(revision) -> revision != desired_revision
    },
    dependencies,
    quarantine,
    availability,
    glances,
  ))
}

fn extension_availability(
  cached: Option(runtime_state.Cached),
  discovery: session_catalog.Snapshot,
) -> dict.Dict(String, Bool) {
  let failures =
    option.map(cached, fn(value) {
      composition.inactive(value.composition) |> list.map(fn(item) { item.0 })
    })
    |> option.unwrap([])
  let selected =
    option.map(cached, fn(value) {
      composition.extensions(value.composition)
      |> list.map(fn(item) { item.name })
    })
    |> option.unwrap([])

  list.map(
    discovery.candidates
      |> list.filter(fn(candidate) {
        candidate.kind == capability_catalog.Extension
      }),
    fn(candidate) {
      #(
        candidate.id,
        list.contains(selected, candidate.id)
          && !list.contains(failures, candidate.id),
      )
    },
  )
  |> dict.from_list
}

fn observed_quarantine(
  inventory: session_catalog.Inventory,
  cached: Option(runtime_state.Cached),
) -> List(extension.Quarantined) {
  list.append(
    inventory.quarantined,
    list.filter_map(
      option.map(cached, fn(value) { composition.inactive(value.composition) })
        |> option.unwrap([]),
      fn(failure) {
        list.find(inventory.installed, fn(item) { item.name == failure.0 })
        |> result.map(fn(item) {
          extension.Quarantined(item.name, item.description, failure.1)
        })
      },
    ),
  )
}

/// Reuse immutable discovery facts from observations and actual preparations.
pub fn retained_basis(
  state: runtime_state.State,
) -> List(runtime_state.Desired) {
  list.append(
    dict.values(state.desired),
    dict.values(state.compositions)
      |> list.filter_map(fn(cached) { option.to_result(cached.basis, Nil) }),
  )
}
