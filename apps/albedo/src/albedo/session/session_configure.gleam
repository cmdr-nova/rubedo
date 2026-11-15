//// Validate editable session changes without preparing or reloading a kernel.

import albedo/observation/events as view
import albedo_sdk/session_info

import albedo/composition/capability_catalog
import albedo/composition/selection
import albedo/history/conversation
import albedo/kernel/base
import albedo/model_loop/loop
import albedo/observation/bus
import albedo/refusal.{type Refusal}
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo/session/session_configuration as config
import albedo/session/session_extensions
import albedo/session/session_history
import albedo/session/session_provider
import albedo/session/session_state
import albedo/session/turn
import albedo/storage/session_personas as session_persona
import albedo_clock
import albedo_model as types
import albedo_sdk/context_limits
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import albedo_sdk/settings_store
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub type Request {
  Conditional(expected: config.Version, patch: config.Patch)
  SelectModel(
    model: String,
    provider: option.Option(String),
    effort: option.Option(String),
  )
  SwitchModel(
    model: String,
    provider: String,
    note: #(types.Input, transcript.Kind),
    timestamp: Int,
  )
  SelectEffort(level: String)
  SelectContextWindow(tokens: option.Option(Int))
  /// The person's own name for the session; None clears it.
  SelectName(name: option.Option(String))
}

pub fn change(
  state: session_state.State(message),
  request: Request,
) -> #(session_state.State(message), Result(config.Configuration, Refusal)) {
  let ledger = runtime.ledger(state.host)
  let prepared = {
    use current <- result.try(
      store.snapshot(ledger, config.read_in(_, state.info.id))
      |> refusal.storage,
    )
    use #(expected, patch) <- result.try(request_patch(state, current, request))
    use _ <- result.try(
      case
        current.revision == expected.revision
        && current.family.revision == expected.family_revision
      {
        True -> Ok(Nil)
        False -> Error(refusal.ConfigurationChanged)
      },
    )
    use _ <- result.try(case patch.persona, patch.persona_snapshot {
      Some(Some(id)), Some(selected) if id == selected.id -> Ok(Nil)
      Some(None), None -> Ok(Nil)
      None, _ -> Ok(Nil)
      _, _ -> Error(refusal.PersonaNotFound)
    })
    use candidate <- result.try(normalize_strategies(
      config.apply(current, patch),
      patch.selection.extensions,
      runtime.installed(state.host),
    ))
    // A new model/profile must not inherit a previous billable opt-in.
    let candidate = case
      patch.fast == None
      && {
        candidate.provider_profile != current.provider_profile
        || candidate.model != current.model
      }
    {
      True -> config.Configuration(..candidate, fast: False)
      False -> candidate
    }
    let candidate = case
      patch.cyber_access,
      candidate.provider_profile != current.provider_profile
      || candidate.model != current.model
    {
      None, True -> config.Configuration(..candidate, cyber_access: None)
      _, _ -> candidate
    }
    let cyber_changed = candidate.cyber_access != current.cyber_access
    let fast_changed = candidate.fast != current.fast
    let model_changed =
      candidate.provider_profile != current.provider_profile
      || candidate.model != current.model
      || candidate.effort != current.effort
    let window_changed = candidate.context_window != current.context_window
    let selection_changed = candidate.selection != current.selection
    let persona_changed = patch.persona != None
    use _ <- result.try(
      case
        {
          selection_changed
          || persona_changed
          || {
            { model_changed || fast_changed || cyber_changed }
            && !is_switch(request)
          }
        }
        && { turn.running(state.activity) != None || state.booting != None }
      {
        True -> Error(refusal.Busy("session_busy"))
        False -> Ok(Nil)
      },
    )
    let validate = case request {
      Conditional(..) | SelectContextWindow(..) | SelectName(..) ->
        model_changed
      SelectModel(..) | SwitchModel(..) | SelectEffort(..) -> True
    }
    use #(state, observed_provider, candidate) <- result.try(case validate {
      False -> Ok(#(state, None, candidate))
      True ->
        validate_model(state, candidate, request)
        |> result.map(fn(value) { #(value.0, Some(value.1), value.2) })
    })
    use observed_provider <- result.try(
      case
        candidate.fast
        && { fast_changed || model_changed || patch.fast == Some(True) }
      {
        False -> Ok(observed_provider)
        True -> {
          use provider <- result.try(
            configuration.named(state.home, candidate.provider_profile)
            |> result.map_error(refusal.ProviderUnconfigured),
          )
          use _ <- result.try(
            case
              session_provider.fast_mode(
                state,
                candidate.provider_profile,
                candidate.model,
                provider.protocol,
                candidate.effort,
              )
            {
              extension.FastAvailable(_, _) -> Ok(Nil)
              extension.FastUnavailable(reason) ->
                Error(refusal.FastUnsupported(reason))
              extension.FastUnknown(reason) ->
                Error(refusal.FastUnknown(reason))
            },
          )
          Ok(Some(provider))
        }
      },
    )
    use observed_provider <- result.try(case candidate.cyber_access {
      None -> Ok(observed_provider)
      Some("daybreak_blue")
        if patch.cyber_access == None
        && candidate.cyber_access == current.cyber_access
        && candidate.model == current.model
        && candidate.provider_profile == current.provider_profile
      -> Ok(observed_provider)
      Some("daybreak_blue") -> {
        use provider <- result.try(
          configuration.named(state.home, candidate.provider_profile)
          |> result.map_error(refusal.ProviderUnconfigured),
        )
        use _ <- result.try(
          case
            runtime.cyber_access(
              state.host,
              state.info.id,
              state.home,
              candidate.provider_profile,
              provider.extension,
              candidate.model,
              provider.protocol,
            )
          {
            Ok(True) -> Ok(Nil)
            Ok(False) ->
              Error(refusal.Unavailable(
                "Daybreak Blue unavailable for selected account/model",
              ))
            Error(reason) ->
              Error(refusal.Unavailable(
                "cannot verify Daybreak Blue: " <> reason,
              ))
          },
        )
        Ok(Some(provider))
      }
      Some(_) -> Error(refusal.Unavailable("unsupported cyber_access"))
    })
    let protocol = case observed_provider {
      Some(provider) -> provider.protocol
      None -> state.info.protocol
    }
    let model_changed =
      candidate.provider_profile != current.provider_profile
      || candidate.model != current.model
      || candidate.effort != current.effort
      || protocol != state.info.protocol
    use #(saved, renumbered) <- result.try(
      settings_store.lock(
        state.home,
        fn() {
          use _ <- result.try(case observed_provider {
            None -> Ok(Nil)
            Some(observed) -> {
              use current_provider <- result.try(
                configuration.named(state.home, observed.name)
                |> result.map_error(refusal.ProviderUnconfigured),
              )
              case current_provider == observed {
                True -> Ok(Nil)
                False -> Error(refusal.SettingsChanged)
              }
            }
          })
          use choices <- result.try(resolve_choices(state, candidate, patch))

          store.query(ledger, config.commit_in(
            _,
            config.Edit(
              expected,
              candidate,
              protocol,
              choices,
              patch.pin_before,
              fn(db) {
                use _ <- result.try(case patch.persona {
                  None -> Ok(Nil)
                  Some(_) -> {
                    let identity = case patch.persona_snapshot {
                      None ->
                        "the default identity (SYSTEM.md / APPEND_SYSTEM.md)"
                      Some(value) ->
                        value.name
                        <> " ("
                        <> value.id
                        <> "@"
                        <> int.to_string(value.revision)
                        <> ")"
                    }
                    let changed =
                      transcript.note_row(
                        "persona changed",
                        "Persona switched to "
                          <> identity
                          <> ". Previous persona instructions no longer apply.",
                      )
                    use _ <- result.try(conversation.append_note_in(
                      db,
                      candidate.id,
                      changed.0,
                      changed.1,
                      albedo_clock.system_ms(),
                      candidate.provider_profile,
                    ))
                    use _ <- result.try(session_persona.switch_in(
                      db,
                      candidate.id,
                      patch.persona_snapshot,
                    ))
                    conversation.reset_persona_prompt_in(db, candidate.id)
                  }
                })
                case request {
                  SwitchModel(_, _, note, timestamp) ->
                    conversation.append_note_in(
                      db,
                      candidate.id,
                      note.0,
                      note.1,
                      timestamp,
                      candidate.provider_profile,
                    )
                    |> result.replace(Nil)
                  _ -> Ok(Nil)
                }
              },
            ),
          ))
        },
        fn(failure) {
          Error(
            refusal.Unavailable(settings_store.reason(
              failure,
              busy: "settings_unavailable",
            )),
          )
        },
      ),
    )
    let naming_changed =
      patch.name != None
      || patch.model != None
      || patch.provider_profile != None
      || model_changed
    let state = case naming_changed {
      True ->
        session_state.State(..state, title_revision: state.title_revision + 1)
      False -> state
    }
    Ok(#(
      state,
      protocol,
      saved,
      renumbered,
      model_changed,
      window_changed || fast_changed || cyber_changed,
    ))
  }
  case prepared {
    Error(error) -> #(state, Error(error))
    Ok(#(state, protocol, saved, renumbered, model_changed, context_changed)) -> {
      let history = case model_changed {
        True ->
          option.map(state.history, session_history.tag_unknown_provider(
            _,
            state.info.provider,
          ))
        False -> state.history
      }
      let state =
        session_state.State(
          ..state,
          info: session_info.Info(
            ..state.info,
            title: config.display_name(saved),
            provider: saved.provider_profile,
            model: saved.model,
            protocol: protocol,
            effort: saved.effort,
            fast: saved.fast,
            cyber_access: saved.cyber_access,
          ),
          history: history,
          safety_halted: case
            model_changed || saved.cyber_access != state.info.cyber_access
          {
            True -> None
            False -> state.safety_halted
          },
          context: case model_changed || context_changed {
            True -> session_state.unprepared()
            False -> state.context
          },
        )
      let base = "/sessions/" <> state.info.id
      bus.invalidate(
        [
          "/sessions",
          base,
          ..list.map(renumbered, fn(session) { "/sessions/" <> session })
        ],
        [state.info.id, ..renumbered],
        False,
      )
      let state = case request {
        Conditional(_, patch) if patch.persona != None -> {
          // The transaction released durable prompt pins; discard the old
          // identity's in-memory history and provider cache before reloading.
          let state =
            session_state.State(
              ..state,
              history: None,
              pin: loop.Unpinned,
              prepared_head: None,
              latest_usage: None,
              context: session_state.unprepared(),
            )
          session_extensions.refresh_persona(state)
        }
        _ -> state
      }
      let state = state |> session_state.invalidate(view.StaleSession, base)
      let state = case model_changed || context_changed {
        True ->
          state
          |> session_state.invalidate(view.StaleContext, base <> "/context")
        False -> state
      }
      #(state, Ok(saved))
    }
  }
}

fn is_switch(request: Request) -> Bool {
  case request {
    SwitchModel(..) -> True
    _ -> False
  }
}

/// Validate a queued switch without changing saved configuration.
pub fn validate_switch(
  state: session_state.State(message),
  model: String,
  provider: String,
) -> Result(
  #(session_state.State(message), configuration.Provider, config.Configuration),
  Refusal,
) {
  use current <- result.try(
    store.snapshot(runtime.ledger(state.host), config.read_in(_, state.info.id))
    |> refusal.storage,
  )
  validate_model(
    state,
    config.Configuration(
      ..current,
      model: model,
      provider_profile: provider,
      cyber_access: None,
    ),
    SwitchModel(model, provider, #(types.User(""), transcript.Said(None)), 0),
  )
}

fn request_patch(
  state: session_state.State(message),
  current: config.Configuration,
  request: Request,
) -> Result(#(config.Version, config.Patch), Refusal) {
  let empty =
    config.Patch(
      name: None,
      provider_profile: None,
      model: None,
      effort: None,
      fast: None,
      cyber_access: None,
      context_window: None,
      pinned: None,
      archived: None,
      pin_before: None,
      selection: config.SelectionPatch(None, None, None, None),
      catalog_revision: None,
      persona: None,
      apply_persona_defaults: False,
      persona_snapshot: None,
    )
  let expected = config.Version(current.revision, current.family.revision)
  let busy = turn.running(state.activity) != None || state.booting != None
  case request {
    Conditional(expected, patch) -> Ok(#(expected, patch))
    SwitchModel(model, provider, _, _) ->
      Ok(#(
        expected,
        config.Patch(
          ..empty,
          model: Some(model),
          provider_profile: Some(provider),
          cyber_access: Some(None),
        ),
      ))
    SelectModel(model, provider, effort) -> {
      use _ <- result.try(
        case
          busy
          || string.trim(model) == ""
          || string.byte_size(model) > 512
          || string.contains(model, "\r")
          || string.contains(model, "\n")
        {
          True ->
            Error(refusal.Unavailable("model must be nonempty and session idle"))
          False -> Ok(Nil)
        },
      )
      Ok(#(
        expected,
        config.Patch(
          ..empty,
          model: Some(model),
          provider_profile: provider,
          effort: option.map(effort, fn(level) {
            Some(string.trim(string.lowercase(level)))
          }),
        ),
      ))
    }
    SelectEffort(level) -> {
      use _ <- result.try(case busy {
        True ->
          Error(refusal.Unavailable("switching effort requires an idle session"))
        False -> Ok(Nil)
      })
      Ok(#(
        expected,
        config.Patch(
          ..empty,
          effort: Some(Some(string.trim(string.lowercase(level)))),
        ),
      ))
    }
    SelectName(name) -> Ok(#(expected, config.Patch(..empty, name: Some(name))))
    SelectContextWindow(tokens) -> {
      use _ <- result.try(case option.map(tokens, context_limits.is_window) {
        Some(False) ->
          Error(refusal.Unavailable(
            "context window must be a positive token count",
          ))
        _ -> Ok(Nil)
      })
      Ok(#(expected, config.Patch(..empty, context_window: Some(tokens))))
    }
  }
}

/// Choosing one strategy replaces older explicit choices. Incoming null still
/// means inheritance, and conflicting choices in this request remain invalid.
fn normalize_strategies(
  candidate: config.Configuration,
  patch: option.Option(option.Option(dict.Dict(String, option.Option(Bool)))),
  installed: List(extension.Extension),
) -> Result(config.Configuration, Refusal) {
  let strategy = fn(name) {
    installed
    |> list.filter(fn(item) { item.name == name })
    |> extension.compaction
    != None
  }
  case patch {
    Some(Some(changes)) -> {
      let chosen =
        dict.to_list(changes)
        |> list.filter(fn(choice) {
          choice.1 == Some(True) && strategy(choice.0)
        })
      case chosen {
        [] -> Ok(candidate)
        [choice] -> {
          let extensions =
            dict.fold(
              candidate.selection.extensions,
              candidate.selection.extensions,
              fn(choices, name, enabled) {
                case
                  enabled
                  && name != choice.0
                  && strategy(name)
                  && !dict.has_key(changes, name)
                {
                  True -> dict.delete(choices, name)
                  False -> choices
                }
              },
            )
          Ok(
            config.Configuration(
              ..candidate,
              selection: config.Selection(
                ..candidate.selection,
                extensions: extensions,
              ),
            ),
          )
        }
        _ -> Error(refusal.SelectionConflict)
      }
    }
    _ -> Ok(candidate)
  }
}

fn validate_model(
  state: session_state.State(message),
  candidate: config.Configuration,
  request: Request,
) -> Result(
  #(session_state.State(message), configuration.Provider, config.Configuration),
  Refusal,
) {
  use provider <- result.try(
    configuration.named(state.home, candidate.provider_profile)
    |> result.map_error(refusal.ProviderUnconfigured),
  )
  let efforts =
    session_provider.model_efforts(
      state.host,
      state.home,
      candidate.provider_profile,
      candidate.model,
    )
  use _ <- result.try(case candidate.effort {
    None -> Ok(Nil)
    Some("inherit") | Some("default") -> Ok(Nil)
    Some(level) ->
      case session_provider.lists_effort(efforts, level) {
        True -> Ok(Nil)
        False ->
          Error(case request {
            Conditional(..) -> refusal.EffortInvalid
            _ ->
              refusal.Unavailable(case efforts {
                [] ->
                  "model "
                  <> candidate.model
                  <> " does not support reasoning effort"
                _ ->
                  "unsupported reasoning effort: "
                  <> level
                  <> "; available: "
                  <> string.join(list.map(efforts, types.effort_name), ", ")
              })
          })
      }
  })
  use _ <- result.try(case candidate.effort {
    Some("inherit") | Some("default") ->
      session_provider.validate_effort(
        state.host,
        state.home,
        candidate.provider_profile,
        candidate.model,
        candidate.effort,
      )
    _ -> Ok(Nil)
  })
  use state <- result.try(
    session_history.ensure_history(state) |> refusal.storage,
  )
  use inputs <- result.try(
    session_history.projected_for(
      state.history,
      provider.name,
      provider.protocol,
    )
    |> result.map_error(fn(error) {
      case request {
        SelectModel(..) ->
          refusal.Unavailable("cannot switch provider: " <> error)
        _ -> refusal.Unavailable(error)
      }
    }),
  )
  // Validate the latest projection at queue and apply time, before configuration,
  // or a switch note can be saved. The profile's installed extension decides,
  // enabled or not. An extension without profile model rules accepts it.
  use _ <- result.try(
    case
      extension.profile_model(runtime.installed(state.host), provider.extension)
    {
      Some(rules) -> rules.replay(provider, candidate.model, inputs)
      None -> Ok(Nil)
    }
    |> refusal.storage,
  )
  Ok(#(state, provider, candidate))
}

fn resolve_choices(
  state: session_state.State(message),
  candidate: config.Configuration,
  patch: config.Patch,
) -> Result(List(config.Choice), Refusal) {
  use saved <- result.try(
    store.snapshot(runtime.ledger(state.host), config.choices_in(
      _,
      state.info.id,
    ))
    |> refusal.storage,
  )
  let selection = patch.selection
  case
    selection.extensions == None
    && selection.skills == None
    && selection.instructions == None
    && selection.mcp == None
  {
    True -> Ok(saved)
    False -> {
      use catalog <- result.try(
        session_catalog.inspect(
          state.home,
          session_catalog.Inventory(
            runtime.ledger(state.host),
            runtime.base(state.host),
            runtime.installed(state.host),
            runtime.quarantined(state.host),
            runtime.base_defaults(state.host),
            runtime.followers(state.host),
          ),
          state.info.id,
        )
        |> result.map_error(session_catalog.refuse),
      )
      use _ <- result.try(
        case selection.skills != None || selection.instructions != None {
          True ->
            case patch.catalog_revision == Some(catalog.revision) {
              True -> Ok(Nil)
              False -> Error(refusal.CatalogChanged)
            }
          False -> Ok(Nil)
        },
      )
      use choices <- result.try(
        list.try_fold(
          [
            #("extensions", "extension", candidate.selection.extensions),
            #("skills", "skill", candidate.selection.skills),
            #("instructions", "instruction", candidate.selection.instructions),
            #("mcp", "mcp", candidate.selection.mcp),
          ],
          [],
          fn(choices, group) {
            // `python` was an extension in earlier releases; it is now the
            // harness base every session composes, so a choice naming it is
            // satisfied and recorded nowhere.
            let requested =
              dict.to_list(group.2)
              |> list.filter(fn(choice) {
                group.1 != "extension" || choice.0 != base.name
              })
            use resolved <- result.try(
              list.try_map(requested, fn(choice) {
                case
                  list.find(catalog.candidates, fn(row) {
                    capability_catalog.kind_name(row.kind) == group.1
                    && row.id == choice.0
                  })
                {
                  Ok(row) -> {
                    use _ <- result.try(
                      case
                        choice.1 && { !row.valid || row.shadowed_by != None }
                      {
                        True -> Error(refusal.CandidateUnavailable)
                        False -> Ok(Nil)
                      },
                    )
                    use key <- result.try(case row.preference_key, choice.1 {
                      Some(key), _ -> Ok(key)
                      None, False ->
                        saved
                        |> list.find(fn(previous) {
                          previous.kind == group.0
                          && previous.candidate == choice.0
                        })
                        |> result.map(fn(previous) { previous.preference_key })
                        |> result.replace_error(refusal.CandidateUnavailable)
                      None, True -> Error(refusal.CandidateUnavailable)
                    })
                    Ok(config.Choice(group.0, choice.0, key, choice.1))
                  }
                  Error(_) ->
                    saved
                    |> list.find(fn(row) {
                      row.kind == group.0
                      && row.candidate == choice.0
                      && { !choice.1 || row.enabled }
                    })
                    |> result.map(fn(row) {
                      config.Choice(..row, enabled: choice.1)
                    })
                    |> result.replace_error(refusal.CandidateUnavailable)
                }
              }),
            )
            use resolved <- result.try(resolve_aliases(
              resolved,
              catalog.candidates,
            ))
            Ok(list.append(choices, resolved))
          },
        ),
      )
      let defaults =
        catalog.candidates
        |> list.filter(fn(row) {
          row.kind == capability_catalog.Extension
          && option.unwrap(row.global_preference, False)
        })
        |> list.map(fn(row) { row.id })
      use _ <- result.try(
        selection.select(
          runtime.installed(state.host),
          defaults,
          dict.to_list(candidate.selection.extensions),
        )
        |> selection.validate_selection
        |> result.replace_error(refusal.SelectionInvalid),
      )
      Ok(choices)
    }
  }
}

/// A discovered replacement owns its setting; an absent source cannot override it.
fn resolve_aliases(
  choices: List(config.Choice),
  candidates: List(session_catalog.Candidate),
) -> Result(List(config.Choice), Refusal) {
  let discovered = fn(choice: config.Choice) {
    list.any(candidates, fn(candidate) {
      candidate.id == choice.candidate
      && candidate.valid
      && candidate.preference_key == Some(choice.preference_key)
    })
  }
  use resolved <- result.try(
    list.try_fold(choices, dict.new(), fn(resolved, choice) {
      case dict.get(resolved, choice.preference_key) {
        Error(_) -> Ok(dict.insert(resolved, choice.preference_key, choice))
        Ok(previous) ->
          case discovered(previous), discovered(choice) {
            False, True ->
              Ok(dict.insert(resolved, choice.preference_key, choice))
            True, False -> Ok(resolved)
            _, _ -> Error(refusal.DuplicateCandidatePreference)
          }
      }
    }),
  )
  Ok(dict.values(resolved))
}
