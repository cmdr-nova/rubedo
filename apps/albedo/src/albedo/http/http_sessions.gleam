//// Session HTTP operations preserve admission decisions and session-owned execution.

import albedo/acp/acp
import albedo/acp/acp_attachments
import albedo/acp/acp_session
import albedo/attachments/media_uploads
import albedo/attachments/pastes
import albedo/attachments/uploads
import albedo/composition/capability_catalog
import albedo/history/conversation
import albedo/http/http_acp
import albedo/http/http_api
import albedo/http/http_catalog
import albedo/http/http_configuration
import albedo/http/http_session_resource
import albedo/http/http_session_stream
import albedo/http/http_side_questions
import albedo/http/http_wire
import albedo/observation/bus
import albedo/observation/context_snapshot
import albedo/refusal.{type Refusal}
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo/session
import albedo/session/child_models
import albedo/session/compaction_action
import albedo/session/family
import albedo/session/registry.{type Config, type Message, SessionDeleted}
import albedo/session/session/creation as session_creation
import albedo/session/session_configuration
import albedo/session/session_deletion
import albedo/session/session_lookup
import albedo/session/session_workspace
import albedo/session/side_question
import albedo/session/turn
import albedo/storage/mail
import albedo/storage/operations
import albedo/storage/requests
import albedo/transfer/moves
import albedo/usage/usage
import albedo/workspace/locations
import albedo_clock
import albedo_sdk/cache_ttl
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/personas
import albedo_sdk/profiles as configuration
import albedo_sdk/session_info
import albedo_sdk/skills/catalog as skills
import albedo_sdk/skills/mentions
import albedo_sdk/storage
import albedo_sdk/store
import albedo_web/etag
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{Get, Patch}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

fn creation_failure(
  ledger: store.Store,
  id: String,
  failure: sdk_http_api.Failure,
  receipt: Option(operations.Receipt),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use record <- result.try(
    conversation.creation(ledger, id) |> result.map_error(refusal.unavailable),
  )
  use creation <- result.try(case record {
    None -> Ok(json.null())
    Some(record) -> http_session_resource.creation(record)
  })
  let status =
    option.map(receipt, fn(receipt) { receipt.http_status })
    |> option.unwrap(201)
  let admission =
    option.map(receipt, fn(receipt) { receipt.status })
    |> option.unwrap(operations.Accepted)
  let decision =
    json.object([
      #("kind", json.string("creation")),
      #("session_id", json.string(id)),
      #("admission", json.string(operations.status_name(admission))),
      #("http_status", json.int(status)),
      #("creation", creation),
      #(
        "decided_at",
        json.nullable(
          case receipt {
            Some(receipt) -> Some(receipt.created_at)
            None -> option.then(record, fn(record) { record.decided_at })
          },
          http_wire.timestamp,
        ),
      ),
      #(
        "deleted_at",
        json.nullable(
          option.then(record, fn(record) { record.deleted_at }),
          http_wire.timestamp,
        ),
      ),
    ])
  Ok(
    sdk_http_api.reply(
      failure.status,
      json.object([
        #("decision", decision),
        ..sdk_http_api.problem_fields(failure)
      ]),
    )
    |> response.set_header("content-type", "application/problem+json"),
  )
}

/// Network catalog verification happens in the HTTP caller, never the registry actor.
/// Existing IDs still reach the registry's normal retry/conflict decision.
fn blue_creation_preflight(
  config: Config,
  host: runtime.Runtime,
  ledger: store.Store,
  id: String,
  intent: session_creation.Intent,
  selection: Result(registry.CreationSelection, Refusal),
) -> Result(Nil, sdk_http_api.Failure) {
  let selected = case selection {
    Ok(value) -> option.then(value.model, option.from_result)
    Error(_) -> None
  }
  case intent {
    session_creation.NewSession(
      provider_profile: profile,
      model: model,
      cyber_access: Some("daybreak_blue"),
      ..,
    ) -> {
      use prior <- result.try(
        conversation.creation(ledger, id)
        |> result.map_error(refusal.unavailable),
      )
      case prior {
        Some(_) -> Ok(Nil)
        None ->
          case session_lookup.info(storage.host(ledger), id) {
            Ok(_) -> Ok(Nil)
            Error(refusal.SessionNotFound) -> {
              use provider <- result.try(
                case selected {
                  Some(#(provider, _)) -> Ok(provider)
                  None ->
                    case profile {
                      Some(name) -> configuration.named(config.home, name)
                      None -> configuration.active(config.home)
                    }
                }
                |> result.map_error(fn(why) {
                  refusal.failure(refusal.ProviderUnconfigured(why))
                }),
              )
              case
                runtime.cyber_access(
                  host,
                  id,
                  config.home,
                  provider.name,
                  provider.extension,
                  case selected {
                    Some(#(_, model)) -> model
                    None -> option.unwrap(model, provider.model)
                  },
                  provider.protocol,
                )
              {
                Ok(True) -> Ok(Nil)
                Ok(False) ->
                  Error(refusal.unavailable(
                    "Daybreak Blue unavailable for selected account/model",
                  ))
                Error(reason) ->
                  Error(refusal.unavailable(
                    "cannot verify Daybreak Blue: " <> reason,
                  ))
              }
            }
            Error(reason) -> Error(refusal.failure(reason))
          }
      }
    }
    _ -> Ok(Nil)
  }
}

pub fn create(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.require_creation(req))
    use submitted <- result.try(http_api.creation(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use #(submitted, attachment) <- result.try(acp_creation(
      config,
      runtime.installed(host),
      ledger,
      id,
      submitted,
      req,
    ))
    // Resolved here, not in the registry: listing models can wait on an
    // endpoint. A missing parent is left for the registry to report.
    let choice = resolve_creation(config, host, ledger, submitted)
    use _ <- result.try(blue_creation_preflight(
      config,
      host,
      ledger,
      id,
      submitted,
      choice,
    ))
    use #(submitted, side_owner) <- result.try(resolve_side_creation(
      registry,
      ledger,
      id,
      submitted,
    ))
    let created =
      registry.create_session_identified(registry, id, submitted, choice)
    case side_owner, submitted {
      Some(worker), session_creation.SideQuestionSession(_, question, _, _) ->
        case read_side_creation_outcome(ledger, id, submitted, created) {
          Some(committed) ->
            session.settle_side_continuation(worker, question, id, committed)
          None -> Nil
        }
      _, _ -> Nil
    }
    case created {
      Error(refusal.SessionExists) ->
        creation_failure(
          ledger,
          id,
          refusal.failure(refusal.SessionExists),
          None,
        )
      Error(refusal.SessionDeleted) ->
        creation_failure(
          ledger,
          id,
          refusal.failure(refusal.SessionDeleted),
          None,
        )
      Error(reason) -> Error(refusal.failure(reason))
      Ok(receipt) if receipt.status != operations.Accepted ->
        creation_failure(ledger, id, rejection_failure(receipt), Some(receipt))
      Ok(_) -> {
        use _ <- result.try(case attachment, submitted {
          Some(#(digest, catalogues)),
            session_creation.AcpSession(_, servers, _)
          -> http_acp.install_created(ledger, id, digest, servers, catalogues)
          _, _ -> Ok(Nil)
        })
        use worker <- result.try(
          registry.lookup(registry, id)
          |> result.map_error(refusal.failure),
        )
        use captured <- result.try(
          session.capture(worker) |> result.map_error(refusal.failure),
        )
        use value <- result.try(http_session_resource.encode(
          config.token,
          runtime.ledger(host),
          captured,
          100,
        ))
        bus.invalidate(["/sessions", "/sessions/" <> id], [id], True)
        Ok(
          sdk_http_api.reply(201, value)
          |> response.set_header("location", "/sessions/" <> id),
        )
      }
    }
  }
  http_api.answer(outcome)
}

/// Freeze the imported revision and resolve model catalogs outside the registry.
fn resolve_creation(
  config: Config,
  host: runtime.Runtime,
  ledger: store.Store,
  intent: session_creation.Intent,
) -> Result(registry.CreationSelection, Refusal) {
  case intent {
    session_creation.NewSession(
      workspace:,
      provider_profile:,
      model:,
      persona:,
      ..,
    ) -> {
      use selected <- result.try(case persona {
        None -> Ok(None)
        Some(_) -> {
          use workspace <- result.try(
            locations.workspace(workspace)
            |> result.map(location.to_string)
            |> result.map_error(refusal.workspace),
          )
          resolve_persona(host, ledger, workspace, persona)
        }
      })
      let requested = case model {
        Some(_) -> None
        None -> option.then(selected, fn(value) { value.model })
      }
      use choice <- result.try(case requested {
        None -> Ok(None)
        Some(requested) -> {
          use profiles <- result.try(
            configuration.providers(config.home)
            |> result.map_error(refusal.ProviderUnconfigured),
          )
          let named =
            list.find(profiles, fn(provider) {
              string.starts_with(requested, provider.name <> "/")
            })
          use provider <- result.try(
            case named {
              Ok(provider) -> Ok(provider)
              Error(_) ->
                case provider_profile {
                  Some(name) -> configuration.named(config.home, name)
                  None -> configuration.active(config.home)
                }
            }
            |> result.map_error(refusal.ProviderUnconfigured),
          )
          let base =
            session_info.Info(
              "",
              "",
              workspace,
              provider.name,
              provider.model,
              provider.protocol,
              session_info.Idle,
              None,
              None,
              False,
              None,
            )
          child_models.resolve(host, config.home, base, requested)
          |> result.map(fn(choice) { Some(Ok(choice)) })
        }
      })
      Ok(registry.CreationSelection(selected, choice))
    }
    session_creation.ChildSession(parent_id:, model:, persona:, ..) -> {
      use above <- result.try(session_lookup.info(
        storage.host(ledger),
        parent_id,
      ))
      use desired <- result.try(
        store.snapshot(ledger, session_configuration.read_in(_, parent_id))
        |> refusal.storage,
      )
      use selected <- result.try(resolve_persona(
        host,
        ledger,
        desired.workspace,
        persona,
      ))
      let requested = case model {
        Some(model) -> model
        None ->
          option.then(selected, fn(value) { value.model }) |> option.unwrap("")
      }
      let choice = child_models.resolve(host, config.home, above, requested)
      Ok(registry.CreationSelection(selected, Some(choice)))
    }
    _ -> Ok(registry.CreationSelection(None, None))
  }
}

fn resolve_persona(
  host: runtime.Runtime,
  ledger: store.Store,
  workspace: String,
  selected: Option(String),
) -> Result(Option(personas.Definition), Refusal) {
  case selected {
    None -> Ok(None)
    Some(_) -> {
      use extensions <- result.try(runtime.global(host) |> refusal.storage)
      extension.persona_catalog(ledger, extensions)
      |> personas.resolve(workspace, selected)
      |> result.map_error(persona_refusal)
    }
  }
}

fn persona_refusal(error: personas.Error) -> Refusal {
  case error {
    personas.NotFound -> refusal.PersonaNotFound
    personas.Invalid(reason) ->
      refusal.Unavailable("invalid persona: " <> reason)
    personas.Storage(reason) -> refusal.Unavailable(reason)
  }
}

// An ambiguous reply can follow a durable commit. Keep the claim until a
// retained decision proves whether this target consumed the continuation.
fn read_side_creation_outcome(
  ledger: store.Store,
  id: String,
  submitted: session_creation.Intent,
  outcome: Result(operations.Receipt, Refusal),
) -> Option(Bool) {
  case outcome {
    Ok(receipt) -> Some(receipt.status == operations.Accepted)
    Error(_) ->
      case conversation.creation(ledger, id) {
        Ok(Some(record)) ->
          Some(
            record.submitted
            == Some(session_creation.encode(submitted) |> json.to_string),
          )
        _ -> None
      }
  }
}

/// An ACP creation carries its attachment token and gets its overlay
/// identities here. The attachment is installed only by the request that
/// creates the session; a resend after the session exists recovers the
/// decision and installs nothing.
fn acp_creation(
  config: Config,
  installed: List(extension.Extension),
  ledger: store.Store,
  id: String,
  submitted: session_creation.Intent,
  req: request.Request(BitArray),
) -> Result(
  #(session_creation.Intent, Option(#(acp.Digest, acp_attachments.Catalogues))),
  sdk_http_api.Failure,
) {
  case submitted {
    session_creation.AcpSession(workspace, servers, _) -> {
      use digest <- result.try(http_api.require_attachment_token(req))
      use servers <- result.try(http_acp.resolve_servers(installed, servers))
      use identities <- result.try(
        acp.identities(config.home, servers)
        |> result.map_error(sdk_http_api.Failure(503, "daemon_unavailable", _)),
      )
      let fresh = case history.get(storage.host(ledger), id) {
        Ok(_) -> None
        Error(_) -> Some(digest)
      }
      // The overlay is checked strictly before the creation can commit; a
      // resend of an existing session's creation starts nothing.
      use catalogues <- result.try(case fresh {
        None -> Ok([])
        Some(_) ->
          case locations.workspace(workspace) {
            Ok(at) ->
              http_acp.probe_overlay(installed, servers, location.to_string(at))
            // The registry reports the workspace failure.
            Error(_) -> Ok([])
          }
      })
      Ok(#(
        session_creation.AcpSession(workspace, servers, identities),
        option.map(fresh, fn(attachment) { #(attachment, catalogues) }),
      ))
    }
    _ -> Ok(#(submitted, None))
  }
}

fn missing_session_decision(
  ledger: store.Store,
  id: String,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use creation <- result.try(
    conversation.creation(ledger, id) |> result.map_error(refusal.unavailable),
  )
  case creation {
    Some(record) if record.deleted_at != None ->
      creation_failure(
        ledger,
        id,
        refusal.failure(refusal.SessionDeleted),
        None,
      )
    _ -> {
      use receipt <- result.try(
        operations.lookup(ledger, id) |> result.map_error(refusal.unavailable),
      )
      case receipt {
        Some(receipt)
          if receipt.operation.kind == operations.Create
          && receipt.operation.target == id
          && receipt.status != operations.Accepted
        ->
          creation_failure(
            ledger,
            id,
            rejection_failure(receipt),
            Some(receipt),
          )
        _ -> Error(refusal.failure(refusal.SessionNotFound))
      }
    }
  }
}

pub type Representation {
  Snapshot
  Configuration
  Status
  Events
}

pub fn read(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
  representation: Representation,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    let allowed = case representation {
      Snapshot -> ["tail"]
      Events -> ["tail", "after_generation", "after_seq"]
      Configuration | Status -> []
    }
    use parameters <- result.try(sdk_http_api.parameters(req, allowed))
    let watching = representation == Events
    use _ <- result.try(case watching {
      True -> sdk_http_api.accepts_events(req)
      False -> sdk_http_api.accepts_json(req)
    })
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    case representation {
      Configuration -> {
        case conversation.capture(runtime.ledger(host), id) {
          Error(refusal.SessionNotFound) ->
            missing_session_decision(runtime.ledger(host), id)
          Error(reason) -> Error(refusal.failure(reason))
          Ok(captured) ->
            Ok(
              sdk_http_api.reply(
                200,
                http_configuration.encode(captured.configuration),
              )
              |> response.set_header(
                "etag",
                http_configuration.etag(captured.configuration),
              ),
            )
        }
      }
      Status -> {
        case registry.lookup(registry, id) {
          Error(refusal.SessionNotFound) ->
            missing_session_decision(runtime.ledger(host), id)
          Error(reason) -> Error(refusal.failure(reason))
          Ok(worker) -> {
            use read <- result.try(
              session.status_read(worker)
              |> result.map_error(refusal.unavailable),
            )
            use glances <- result.try(case read.glances {
              // The stream has published them already: no composition read.
              Some(glances) -> Ok(glances)
              None ->
                runtime.observe_composition(host, config.home, id)
                |> result.map(fn(observed) { observed.glances })
                |> result.map_error(fn(failure) {
                  refusal.failure(session_catalog.refuse(failure))
                })
            })
            Ok(sdk_http_api.reply(
              200,
              http_session_resource.status(read, glances),
            ))
          }
        }
      }
      Snapshot | Events -> {
        use tail <- result.try(sdk_http_api.integer_parameter(
          parameters,
          "tail",
          100,
          200,
        ))
        use after <- result.try(http_session_stream.cursor(parameters, watching))
        case registry.lookup(registry, id) {
          Error(refusal.SessionNotFound) ->
            missing_session_decision(runtime.ledger(host), id)
          Error(reason) -> Error(refusal.failure(reason))
          Ok(worker) ->
            case watching {
              True ->
                http_session_stream.attach(
                  config.token,
                  runtime.ledger(host),
                  worker,
                  tail,
                  after,
                  live,
                )
              False -> {
                use captured <- result.try(
                  session.capture(worker) |> result.map_error(refusal.failure),
                )
                use value <- result.try(http_session_resource.encode(
                  config.token,
                  runtime.ledger(host),
                  captured,
                  tail,
                ))
                Ok(sdk_http_api.reply(200, value))
              }
            }
        }
      }
    }
  }
  http_api.answer(outcome)
}

pub fn catalog(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["kind", "limit", "next"]),
    )
    use limit <- result.try(http_api.limit_parameter(parameters, 50))
    let kind = list.key_find(parameters, "kind") |> result.unwrap("")
    use _ <- result.try(
      case
        list.contains(
          ["", "extensions", "skills", "instructions", "mcp", "commands"],
          kind,
        )
      {
        True -> Ok(Nil)
        False -> Error(sdk_http_api.invalid("unknown catalog kind"))
      },
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use observed <- result.try(
      runtime.observe_catalog(host, config.home, id)
      |> result.map_error(fn(failure) {
        refusal.failure(session_catalog.refuse(failure))
      }),
    )
    let candidates =
      result.map(observed.discovery, fn(discovery) { discovery.candidates })
      |> result.unwrap([])
      |> list.filter(fn(candidate) {
        case kind {
          "" -> True
          "extensions" -> candidate.kind == capability_catalog.Extension
          "skills" -> candidate.kind == capability_catalog.Skill
          "instructions" -> candidate.kind == capability_catalog.Instruction
          "mcp" -> candidate.kind == capability_catalog.Mcp
          _ -> False
        }
      })
    let loaded_commands = case kind {
      "" | "commands" -> http_catalog.commands(observed)
      _ -> []
    }
    let native_commands = case observed.loaded_revision, observed.discovery {
      None, Ok(discovery) if kind == "" || kind == "commands" ->
        Some(http_catalog.native_commands(runtime.installed(host), discovery))
      _, _ -> None
    }
    let commands = option.unwrap(native_commands, loaded_commands)
    let command_revision =
      option.unwrap(observed.loaded_revision, {
        result.map(observed.discovery, fn(discovery) { discovery.revision })
        |> result.unwrap("unloaded")
      })
    let binding = http_api.page_binding(req, parameters)
    use cursor <- result.try(case list.key_find(parameters, "next") {
      Error(_) -> Ok(#("", 0))
      Ok(token) -> {
        use state <- result.try(
          sdk_http_api.page_state(config.token, binding, token)
          |> result.map_error(fn(_) {
            sdk_http_api.invalid(
              "catalog continuation does not belong to this query",
            )
          }),
        )
        use cursor <- result.try(
          json.parse(state, {
            use section <- decode.field("section", decode.string)
            use offset <- decode.field("offset", decode.int)
            use revision <- decode.field("revision", decode.string)
            decode.success(#(section, offset, revision))
          })
          |> result.map_error(fn(_) {
            sdk_http_api.invalid("invalid catalog continuation")
          }),
        )
        let revision = case cursor.0 {
          "discovery" ->
            result.map(observed.discovery, fn(discovery) { discovery.revision })
            |> result.unwrap("")
          "loaded" -> command_revision
          _ -> ""
        }
        use _ <- result.try(
          case cursor.1 >= 0 && revision != "" && cursor.2 == revision {
            True -> Ok(Nil)
            False ->
              Error(sdk_http_api.Failure(
                409,
                "catalog_changed",
                "catalog continuation belongs to an earlier observation",
              ))
          },
        )
        Ok(#(cursor.0, cursor.1))
      }
    })
    let offset = fn(section) {
      case cursor.0 == section {
        True -> cursor.1
        False -> 0
      }
    }
    use shown_candidates <- result.try(http_api.bounded_catalog(
      list.drop(candidates, offset("discovery"))
        |> list.take(limit)
        |> list.map(http_catalog.encode),
      262_144,
    ))
    use shown_commands <- result.try(http_api.bounded_catalog(
      list.drop(commands, offset("loaded")) |> list.take(limit),
      262_144,
    ))
    let next = fn(section, position, total, revision) {
      case position < total {
        False -> json.null()
        True ->
          json.string(sdk_http_api.page_token(
            config.token,
            binding,
            json.to_string(
              json.object([
                #("section", json.string(section)),
                #("offset", json.int(position)),
                #("revision", json.string(revision)),
              ]),
            ),
          ))
      }
    }
    Ok(sdk_http_api.reply(
      200,
      json.object(
        list.append(
          [
            #("discovery", case observed.discovery {
              Error(_) -> json.null()
              Ok(discovery) ->
                json.object([
                  #("revision", json.string(discovery.revision)),
                  #("workspace", json.string(discovery.workspace)),
                  #(
                    "candidates",
                    json.array(shown_candidates, fn(value) { value }),
                  ),
                  #(
                    "diagnostics",
                    json.array(
                      list.take(discovery.diagnostics, 200),
                      fn(detail) {
                        sdk_http_api.reason(
                          "discovery_diagnostic",
                          sdk_http_api.scalar_prefix(detail, 256),
                        )
                      },
                    ),
                  ),
                  #(
                    "next",
                    next(
                      "discovery",
                      offset("discovery") + list.length(shown_candidates),
                      list.length(candidates),
                      discovery.revision,
                    ),
                  ),
                ])
            }),
            #("discovery_failure", case observed.discovery {
              Ok(_) -> json.null()
              Error(reason) ->
                sdk_http_api.reason(
                  "discovery_unavailable",
                  session_catalog.failure_text(reason),
                )
            }),
            #(
              "loaded",
              json.object([
                #(
                  "revision",
                  json.nullable(observed.loaded_revision, json.string),
                ),
                #(
                  "commands",
                  json.array(
                    case native_commands {
                      Some(_) -> []
                      None -> shown_commands
                    },
                    fn(value) { value },
                  ),
                ),
                #(
                  "next",
                  next(
                    "loaded",
                    offset("loaded") + list.length(shown_commands),
                    list.length(commands),
                    command_revision,
                  ),
                ),
              ]),
            ),
          ],
          case native_commands {
            None -> []
            Some(_) -> [
              #(
                "native_commands",
                json.array(shown_commands, fn(value) { value }),
              ),
            ]
          },
        ),
      ),
    ))
  }
  http_api.answer(outcome)
}

/// The message with each available skill it mentions, activated once in
/// mention order. Names that are not skills stay literal text.
fn expand_skill_mentions(
  worker: session.Session,
  names: List(String),
  text: String,
) -> Result(String, String) {
  case names {
    [] -> Ok(text)
    _ -> {
      use #(commands, context) <- result.try(session.commands(worker))
      let activators =
        list.filter_map(names, fn(name) {
          let wanted = skills.command_name(name)
          use item <- result.try(
            list.find(commands, fn(item) { item.name == wanted }),
          )
          option.to_result(item.skill_activation, Nil)
        })
      use activations <- result.try(
        list.try_map(activators, fn(activate) { activate(context, "") }),
      )
      Ok(skills.mention_prompt(text, activations))
    }
  }
}

/// Only a leading editor text block can invoke a slash command. Rendered
/// context following the command remains part of its arguments.
fn acp_skill_activation(
  worker: session.Session,
  blocks: List(acp.Block),
  model_text: String,
) -> Result(Option(skills.Activation), String) {
  case blocks {
    [acp.TextBlock(text: "/" <> _, ..), ..] -> {
      use #(commands, context) <- result.try(session.commands(worker))
      let invocation =
        list.find_map(commands, fn(item) {
          use activate <- result.try(option.to_result(
            item.skill_activation,
            Nil,
          ))
          let rest = string.remove_prefix(model_text, item.name)
          let arguments = string.trim_start(rest)
          case rest != model_text && { rest == "" || arguments != rest } {
            True -> Ok(#(activate, arguments))
            False -> Error(Nil)
          }
        })
      case invocation {
        Ok(#(activate, arguments)) ->
          activate(context, arguments) |> result.map(Some)
        Error(Nil) -> Ok(None)
      }
    }
    _ -> Ok(None)
  }
}

pub fn input(
  config: Config,
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use input <- result.try(http_api.input(req))
    let #(kind, client) = case input {
      http_api.MessageInput(client_id: client, ..) -> #(
        operations.Message,
        client,
      )
      http_api.ContinueInput(client) -> #(operations.Continue, client)
      http_api.SkillInput(_, _, _, client) -> #(operations.Skill, client)
      http_api.CommandInput(_, _, client) -> #(operations.Command, client)
      http_api.AcpPromptInput(_) -> #(operations.AcpPrompt, None)
    }
    let request =
      operations.Request(
        input_id,
        etag.strong(http_api.input_intent(input) |> json.to_string),
        kind,
        id,
        client,
      )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use prior <- result.try(
      operations.check(ledger, request)
      |> result.map_error(fn(reason) {
        refusal.failure(case reason {
          refusal.IdConflict -> refusal.InputConflict
          _ -> reason
        })
      }),
    )
    use token <- result.try(http_api.attachment_token(req))
    use _ <- result.try(case prior {
      // a lost-answer retry re-uploads clips the first send already took.
      Some(operations.Receipt(status: operations.Accepted, ..)) ->
        Ok(media_uploads.consume(
          config.home,
          id,
          http_api.upload_references(input),
        ))
      Some(_) -> Ok(Nil)
      None -> {
        use _ <- result.try(case moves.moved(ledger, id) {
          Ok(Some(record)) -> {
            let moved = moves.refusal(record)
            Error(sdk_http_api.Failure(409, moved.code, moved.detail))
          }
          Ok(None) -> Ok(Nil)
          Error(reason) -> Error(sdk_http_api.Failure(500, "storage", reason))
        })
        use marker <- result.try(
          history.acp_marker(storage.host(ledger), id)
          |> result.map_error(refusal.unavailable),
        )
        use _ <- result.try(case marker, input {
          None, http_api.AcpPromptInput(..) | Some(_), _ ->
            http_acp.guard_input(marker, id, input, token)
          None, _ -> Ok(Nil)
        })
        let prepared = {
          use worker <- result.try(registry.lookup(registry, id))
          use prepared <- result.try(prepare_input(
            config,
            host,
            worker,
            input,
            id,
            input_id,
            input_id,
          ))
          case input, token {
            // The lease is checked again inside the session actor, at the
            // moment the input is taken.
            http_api.AcpPromptInput(..), Some(digest) ->
              session.admit_acp(worker, request, prepared, digest)
            _, _ -> session.admit_durable(worker, request, prepared)
          }
        }
        case prepared {
          Ok(operations.Receipt(status: operations.Accepted, ..)) ->
            Ok(media_uploads.consume(
              config.home,
              id,
              http_api.upload_references(input),
            ))
          Ok(_) -> Ok(Nil)
          Error(reason) -> {
            let failure = refusal.failure(reason)
            case failure.status >= 500 {
              True -> Error(failure)
              False ->
                operations.reject(
                  ledger,
                  request,
                  operations.Rejection(
                    failure.status,
                    failure.code,
                    failure.detail,
                  ),
                )
                |> result.replace(Nil)
                |> result.map_error(refusal.failure)
            }
          }
        }
      }
    })
    use result <- result.try(input_outcome(ledger, id, input_id))
    Ok(input_decision_response(result))
  }
  http_api.answer(outcome)
}

/// The submission `input` makes. Pasted text and attached files are saved
/// under `files_key`: the input's id, or a fresh key for an edit, so an edit
/// never rewrites a file the version already read points to.
fn prepare_input(
  config: Config,
  host: runtime.Runtime,
  worker: session.Session,
  input: http_api.Input,
  session_id: String,
  input_id: String,
  files_key: String,
) -> Result(turn.Submission, Refusal) {
  let client = case input {
    http_api.MessageInput(client_id: client, ..)
    | http_api.ContinueInput(client)
    | http_api.SkillInput(_, _, _, client)
    | http_api.CommandInput(_, _, client) -> option.unwrap(client, "")
    http_api.AcpPromptInput(_) -> ""
  }
  case input {
    http_api.MessageInput(text, uploaded, pasted, files, _) -> {
      use images <- result.try(
        list.try_map(uploaded, fn(uploaded) {
          case uploaded {
            http_api.ImageUpload(mime_type, data) ->
              media_uploads.media(mime_type, data)
            http_api.UploadReference(upload) ->
              media_uploads.read(
                config.home,
                session_id,
                upload,
                albedo_clock.system_seconds(),
              )
          }
        }),
      )
      use _ <- result.try(
        case string.trim(text) != "" || images != [] || files != [] {
          True -> Ok(Nil)
          False -> Error(refusal.MessageEmpty)
        },
      )
      // Refuse files before saving any paste. The session checks the
      // workspace again when it admits the input.
      use checked <- result.try(case files {
        [] -> Ok([])
        _ -> {
          use capture <- result.try(session.capture(worker))
          use workspace <- result.try(
            location.parse(capture.info.cwd) |> refusal.storage,
          )
          uploads.check(files, workspace)
        }
      })
      use expanded <- result.try(
        pastes.expand(text, pasted, config.home, session_id, files_key)
        |> refusal.storage,
      )
      use expanded <- result.try(
        expand_skill_mentions(worker, mentions.names(text), expanded)
        |> refusal.storage,
      )
      use #(expanded, attached) <- result.try(
        uploads.expand(expanded, checked, config.home, session_id, files_key)
        |> refusal.storage,
      )
      Ok(turn.Submission(
        text,
        expanded,
        client,
        turn.Chat,
        images,
        Some(input_id),
        Some(input_id),
        Some(text),
        attached,
        None,
      ))
    }
    http_api.ContinueInput(_) -> Ok(session.continuation(client, input_id))
    http_api.AcpPromptInput(blocks) -> {
      use images <- result.try(
        acp.images(blocks) |> result.replace_error(refusal.ImageInvalid),
      )
      let display = acp.render_display(blocks)
      let model_text = acp.render_model(blocks)
      let user_text =
        blocks
        |> list.filter_map(fn(block) {
          case block {
            acp.TextBlock(text:, ..) -> Ok(text)
            _ -> Error(Nil)
          }
        })
        |> string.join("\n")
      use activation <- result.try(
        acp_skill_activation(worker, blocks, model_text)
        |> refusal.storage,
      )
      use expanded <- result.try(
        case activation {
          Some(skill) -> Ok(skills.activation_prompt(skill))
          None ->
            expand_skill_mentions(worker, mentions.names(user_text), model_text)
        }
        |> refusal.storage,
      )
      Ok(turn.Submission(
        display,
        expanded,
        client,
        turn.Acp,
        images,
        Some(input_id),
        Some(input_id),
        Some(user_text),
        [],
        option.map(activation, skills.activation_loaded),
      ))
    }
    http_api.SkillInput(candidate_id, revision, arguments, _) -> {
      use capture <- result.try(session.capture(worker))
      use snapshot <- result.try(
        session_catalog.inspect(
          config.home,
          runtime.inventory(host),
          capture.info.id,
        )
        |> result.map_error(session_catalog.refuse),
      )
      use _ <- result.try(case snapshot.revision == revision {
        True -> Ok(Nil)
        False -> Error(refusal.CatalogChanged)
      })
      use selected <- result.try(
        list.find(snapshot.candidates, fn(candidate) {
          candidate.id == candidate_id
          && candidate.kind == capability_catalog.Skill
          && candidate.valid
          && candidate.eligible
          && candidate.shadowed_by == None
        })
        |> result.replace_error(refusal.Unavailable("skill is not eligible")),
      )
      use name <- result.try(option.to_result(
        selected.preference_key,
        refusal.Unavailable("skill has no identity"),
      ))
      use #(commands, context) <- result.try(
        session.commands(worker) |> refusal.storage,
      )
      use command <- result.try(
        list.find(commands, fn(command) { command.name == "/" <> name })
        |> result.replace_error(refusal.Unavailable("skill is not loaded")),
      )
      use activate <- result.try(option.to_result(
        command.skill_activation,
        refusal.Unavailable("skill is not a turn input"),
      ))
      use activation <- result.try(
        activate(context, arguments) |> refusal.storage,
      )
      Ok(turn.Submission(
        skills.activation_display(activation),
        skills.activation_prompt(activation),
        client,
        turn.Chat,
        [],
        Some(input_id),
        Some(input_id),
        Some(skills.activation_display(activation)),
        [],
        Some(skills.activation_loaded(activation)),
      ))
    }
    http_api.CommandInput(command_id, supplied, _) -> {
      use #(commands, context) <- result.try(
        session.commands(worker) |> refusal.storage,
      )
      use selected <- result.try(
        list.find(commands, fn(command) { command.name == command_id })
        |> result.replace_error(refusal.Unavailable("unknown input command")),
      )
      use arguments <- result.try(
        decode.run(supplied, decode.dict(decode.string, decode.string))
        |> result.replace_error(refusal.Unavailable(
          "command arguments must be declared strings",
        )),
      )
      use #(display, text, skill) <- result.try(
        command.prepare_input(selected, context, arguments) |> refusal.storage,
      )
      Ok(turn.Submission(
        display,
        text,
        client,
        turn.Chat,
        [],
        Some(input_id),
        Some(input_id),
        None,
        [],
        skill,
      ))
    }
  }
}

fn input_outcome(
  ledger: store.Store,
  session_id: String,
  id: String,
) -> Result(operations.InputOutcome, sdk_http_api.Failure) {
  use known <- result.try(
    operations.input_outcome(ledger, id)
    |> result.map_error(refusal.unavailable),
  )
  case known {
    Some(outcome)
      if outcome.receipt.operation.target == session_id
      && outcome.receipt.operation.kind != operations.Create
    -> Ok(outcome)
    Some(_) ->
      Error(sdk_http_api.Failure(
        409,
        "input_conflict",
        "identity belongs to another resource",
      ))
    None -> {
      use _ <- result.try(
        operations.validate_id(id, usage.now())
        |> result.map_error(refusal.failure),
      )
      Error(sdk_http_api.Failure(
        404,
        "input_unknown",
        "input decision is not known",
      ))
    }
  }
}

fn input_decision_response(
  outcome: operations.InputOutcome,
) -> response.Response(mist.ResponseData) {
  case outcome.receipt.status {
    operations.Accepted ->
      sdk_http_api.reply(outcome.receipt.http_status, http_wire.input(outcome))
    _ -> {
      let fields =
        sdk_http_api.problem_fields(rejection_failure(outcome.receipt))
      sdk_http_api.reply(
        outcome.receipt.http_status,
        json.object([
          #(
            "decision",
            json.object([
              #("kind", json.string("input")),
              #("input", http_wire.input(outcome)),
            ]),
          ),
          ..fields
        ]),
      )
      |> response.set_header("content-type", "application/problem+json")
    }
  }
}

fn rejection_failure(receipt: operations.Receipt) -> sdk_http_api.Failure {
  case receipt.rejection {
    Some(reason) ->
      sdk_http_api.Failure(reason.status, reason.code, reason.detail)
    None ->
      sdk_http_api.Failure(
        receipt.http_status,
        "rejection_unavailable",
        "the retained decision has no recorded rejection detail",
      )
  }
}

pub fn input_read(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use input <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    Ok(sdk_http_api.reply(200, http_wire.input(input)))
  }
  http_api.answer(outcome)
}

pub fn visit(
  _config: Config,
  registry: Subject(Message),
  id: String,
  visit_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use visit <- result.try(
      session_configuration.visit(runtime.ledger(host), id, visit_id)
      |> result.map_error(refusal.failure),
    )
    case visit.1 {
      True -> bus.invalidate(["/sessions", "/sessions/" <> id], [id], True)
      False -> Nil
    }
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("visit_id", json.string(visit.0.visit_id)),
        #("session_id", json.string(visit.0.session_id)),
        #("opens", json.int(visit.0.opens)),
      ]),
    ))
  }
  http_api.answer(outcome)
}

pub fn cancel(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use token <- result.try(http_api.attachment_token(req))
    use known <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    let terminal =
      known.receipt.status == operations.Rejected
      || known.receipt.delivery == Some(operations.Cancelled)
      || case known.turn {
        Some(turn) -> turn.ended_at != None
        None -> False
      }
    use cancelled <- result.try(case terminal {
      True -> {
        use _ <- result.try(
          acp_session.authorize_cancellation(runtime.ledger(host), id, token)
          |> result.map_error(refusal.failure),
        )
        Ok(session.NotPending)
      }
      False -> {
        use worker <- result.try(
          registry.lookup(registry, id)
          |> result.map_error(refusal.failure),
        )
        session.cancel_input(worker, input_id, token)
        |> result.map_error(refusal.failure)
      }
    })
    let result = case cancelled {
      session.Cancelled -> "cancelled"
      session.InterruptRequested -> "interrupt_requested"
      session.SharedRunning -> "shared_running"
      session.NotPending -> "not_pending"
    }
    use input <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("result", json.string(result)),
        #("input", http_wire.input(input)),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// `POST /sessions/{id}/inputs/{input_id}/hold`: hold a person's waiting
/// message while they edit it, or renew the hold. Nothing queued from it on is
/// read until the edit is saved or released, or the lease runs out unrenewed.
pub fn hold(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(sdk_http_api.empty_body(req))
    use worker <- result.try(waiting_input(registry, id, input_id, req))
    use _ <- result.try(
      session.hold_input(worker, input_id) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([#("lease_ms", json.int(session.hold_ms))]),
    ))
  }
  http_api.answer(outcome)
}

/// `DELETE /sessions/{id}/inputs/{input_id}/hold`: the message is read as it
/// is, in its place in the queue.
pub fn release(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use worker <- result.try(waiting_input(registry, id, input_id, req))
    use _ <- result.try(
      session.release_input(worker, input_id)
      |> result.map_error(refusal.unavailable),
    )
    Ok(response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new())))
  }
  http_api.answer(outcome)
}

/// `POST /sessions/{id}/inputs/{input_id}/edit`: a message body put in place
/// of the person's message still waiting under `input_id`, which keeps its id
/// and its place in the queue and is no longer held.
pub fn edit(
  config: Config,
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use input <- result.try(http_api.input(req))
    use _ <- result.try(case input {
      http_api.MessageInput(..) -> Ok(Nil)
      _ -> Error(refusal.failure(refusal.InputNotEditable))
    })
    use worker <- result.try(waiting_input(registry, id, input_id, req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use submission <- result.try(
      prepare_input(
        config,
        host,
        worker,
        input,
        id,
        input_id,
        input_id <> "-" <> mail.new_id(),
      )
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session.edit_input(worker, submission)
      |> result.map_error(refusal.failure),
    )
    media_uploads.consume(config.home, id, http_api.upload_references(input))
    use edited <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    Ok(sdk_http_api.reply(
      200,
      json.object([#("input", http_wire.input(edited))]),
    ))
  }
  http_api.answer(outcome)
}

/// The session holding `input_id`, an input it accepted; whether the input
/// still waits is the session's to say.
fn waiting_input(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> Result(session.Session, sdk_http_api.Failure) {
  use _ <- result.try(http_api.json_parameters(req, []))
  use host <- result.try(
    registry.host(registry) |> result.map_error(refusal.failure),
  )
  use _ <- result.try(input_outcome(runtime.ledger(host), id, input_id))
  registry.lookup(registry, id) |> result.map_error(refusal.failure)
}

pub fn interrupt(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use captured <- result.try(http_api.interrupt(req))
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use result <- result.try(
      session.interrupt_captured(
        worker,
        captured.run_id,
        captured.through_input_order,
      )
      |> result.map_error(refusal.unavailable),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("run_id", json.nullable(result.run_id, json.string)),
        #(
          "state",
          json.string(case result.requested {
            True -> "requested"
            False -> "already_ended"
          }),
        ),
        #(
          "cancelled_input_ids",
          json.array(result.cancelled_input_ids, json.string),
        ),
        #("warnings", json.array([], fn(value) { value })),
      ]),
    ))
  }
  http_api.answer(outcome)
}

pub type ContextRead {
  Summary
  Section(snapshot_id: String, section_id: String)
  Requests
}

pub fn context(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  representation: ContextRead,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    let allowed = case representation {
      Summary -> []
      Section(..) -> ["page"]
      Requests -> ["after", "since_ms", "limit", "next"]
    }
    use parameters <- result.try(http_api.json_parameters(req, allowed))
    case representation {
      Requests -> {
        use _ <- result.try(
          case
            list.key_find(parameters, "after"),
            list.key_find(parameters, "next")
          {
            Ok(_), Ok(_) ->
              Error(sdk_http_api.invalid("choose after or next, not both"))
            _, _ -> Ok(Nil)
          },
        )
        use host <- result.try(
          registry.host(registry) |> result.map_error(refusal.failure),
        )
        use _ <- result.try(
          session_lookup.info(storage.host(runtime.ledger(host)), id)
          |> result.map_error(refusal.failure),
        )
        use limit <- result.try(http_api.limit_parameter(parameters, 50))
        use after <- result.try(sdk_http_api.integer_parameter(
          parameters,
          "after",
          0,
          9_007_199_254_740_991,
        ))
        use since_ms <- result.try(sdk_http_api.integer_parameter(
          parameters,
          "since_ms",
          0,
          9_007_199_254_740_991,
        ))
        use after <- result.try(http_api.page_offset(
          config.token,
          req,
          parameters,
          "",
          after,
        ))
        use page <- result.try(
          requests.page(runtime.ledger(host), id, after, since_ms, limit + 1)
          |> result.map_error(refusal.unavailable),
        )
        let shown = list.take(page.0, limit)
        let next = case list.length(page.0) > limit, list.last(shown) {
          True, Ok(last) ->
            http_api.continuation(config.token, req, parameters, "", last.id)
          _, _ -> json.null()
        }
        Ok(sdk_http_api.reply(
          200,
          json.object([
            #("items", json.array(shown, http_wire.request)),
            #("next", next),
          ]),
        ))
      }
      Summary | Section(..) -> {
        use worker <- result.try(
          registry.lookup(registry, id)
          |> result.map_error(refusal.failure),
        )
        let expected = case representation {
          Section(snapshot_id, _) -> Some(snapshot_id)
          _ -> None
        }
        use _ <- result.try(
          case representation, list.key_find(parameters, "page") {
            Section(..), Error(_) ->
              Error(sdk_http_api.invalid("page is required"))
            _, _ -> Ok(Nil)
          },
        )
        use snapshot <- result.try(
          session.prepared_context(worker, expected)
          |> result.map_error(fn(reason) {
            case reason {
              refusal.ContextChanged ->
                sdk_http_api.Failure(
                  410,
                  "context_changed",
                  "prepared context changed; refresh the summary",
                )
              _ -> refusal.failure(reason)
            }
          }),
        )
        case representation {
          Section(_, section) -> {
            use page <- result.try(sdk_http_api.integer_parameter(
              parameters,
              "page",
              0,
              9_007_199_254_740_991,
            ))
            use section <- result.try(
              context_snapshot.page(snapshot, section, page)
              |> result.map_error(fn(reason) {
                sdk_http_api.Failure(404, "context_section_unknown", reason)
              }),
            )
            Ok(sdk_http_api.reply(200, http_wire.context_page(section)))
          }
          _ -> Ok(sdk_http_api.reply(200, http_wire.context(snapshot)))
        }
      }
    }
  }
  http_api.answer(outcome)
}

/// Name and preferences are not execution; the selection, the model, and the
/// workspace are.
fn changes_execution(change: http_configuration.Change) -> Bool {
  case change {
    http_configuration.Move(..) -> True
    http_configuration.Edit(patch) ->
      patch.provider_profile != None
      || patch.model != None
      || patch.effort != None
      || patch.persona != None
      || patch.cyber_access != None
      || patch.context_window != None
      || patch.selection
      != session_configuration.SelectionPatch(None, None, None, None)
  }
}

/// An attachment token covers only extensions that are installed compaction
/// strategies.
fn only_compaction_changes(
  changes: dict.Dict(String, option.Option(Bool)),
  host: runtime.Runtime,
) -> Bool {
  let strategies =
    runtime.installed(host)
    |> list.filter(fn(item) { extension.compaction([item]) != None })
    |> list.map(fn(item) { item.name })
  changes
  |> dict.keys
  |> list.all(fn(name) { list.contains(strategies, name) })
}

fn persona_defaults(
  config: Config,
  host: runtime.Runtime,
  observed: conversation.CapturedInfo,
  patch: session_configuration.Patch,
  selected: Option(personas.Definition),
) -> Result(session_configuration.Patch, Refusal) {
  case patch.apply_persona_defaults, selected {
    True, Some(persona) -> {
      let effort = case patch.effort {
        Some(_) -> patch.effort
        None -> option.map(persona.effort, Some)
      }
      case patch.model, persona.model {
        None, Some(model) -> {
          let base =
            session_info.Info(
              ..observed.info,
              provider: option.unwrap(
                patch.provider_profile,
                observed.info.provider,
              ),
            )
          use #(provider, model) <- result.try(child_models.resolve(
            host,
            config.home,
            base,
            model,
          ))
          Ok(
            session_configuration.Patch(
              ..patch,
              model: Some(model),
              provider_profile: Some(option.unwrap(
                patch.provider_profile,
                provider.name,
              )),
              effort: effort,
            ),
          )
        }
        _, _ -> Ok(session_configuration.Patch(..patch, effort: effort))
      }
    }
    _, _ -> Ok(patch)
  }
}

pub fn patch(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  moving: Bool,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use change <- result.try(http_configuration.change(req, moving))
    use token <- result.try(http_api.attachment_token(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let attachment = case http_configuration.attachment_scope(change) {
      http_configuration.Execution -> token
      http_configuration.Extensions(changes) ->
        case only_compaction_changes(changes, host) {
          True -> token
          False -> None
        }
      http_configuration.Forbidden -> None
    }
    use _ <- result.try(case changes_execution(change) && attachment == None {
      True -> http_acp.guard(registry, id)
      False -> Ok(Nil)
    })
    use observed <- result.try(
      conversation.capture(runtime.ledger(host), id)
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(sdk_http_api.require_match(
      req,
      http_configuration.etag(observed.configuration),
    ))
    let version =
      session_configuration.Version(
        observed.configuration.revision,
        observed.family.revision,
      )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use changed <- result.try(case change {
      http_configuration.Edit(patch) -> {
        use selected <- result.try(case patch.persona {
          None -> Ok(None)
          Some(id) ->
            resolve_persona(
              host,
              runtime.ledger(host),
              observed.configuration.workspace,
              id,
            )
            |> result.map_error(refusal.failure)
        })
        use patch <- result.try(
          persona_defaults(config, host, observed, patch, selected)
          |> result.map_error(refusal.failure),
        )
        session.change_configuration(
          worker,
          version,
          session_configuration.Patch(..patch, persona_snapshot: selected),
          attachment,
        )
        |> result.map(fn(capture) { #(capture, json.null()) })
        |> result.map_error(refusal.failure)
      }
      http_configuration.Move(workspace, revision) -> {
        use _ <- result.try(
          case
            revision
            == http_configuration.family_revision(observed.configuration)
          {
            True -> Ok(Nil)
            False -> Error(refusal.failure(refusal.FamilyChanged))
          },
        )
        use recorded <- result.try(
          session.change_workspace(
            worker,
            session_workspace.Request(id, version, workspace),
          )
          |> result.map_error(fn(failure) {
            case failure {
              session_workspace.Destination(failure) ->
                http_api.workspace_failure(failure)
              session_workspace.Native(reason) -> refusal.failure(reason)
            }
          }),
        )
        use warnings <- result.try(
          apply_move_members(
            registry,
            runtime.ledger(host),
            recorded.move_id,
            None,
            [],
          ),
        )
        use report <- result.try(
          session_workspace.report(runtime.ledger(host), recorded)
          |> result.map_error(refusal.unavailable),
        )
        let warnings = case report.superseded_count {
          0 -> warnings
          _ -> [
            sdk_http_api.reason(
              "workspace_superseded",
              int.to_string(report.superseded_count)
                <> " affected sessions were moved again or deleted",
            ),
            ..warnings
          ]
        }
        use capture <- result.try(
          session.capture(worker) |> result.map_error(refusal.failure),
        )
        Ok(#(
          capture,
          json.object([
            #("applied_count", json.int(report.applied_count)),
            #("deferred_count", json.int(report.deferred_count)),
            #("applied_ids", json.array(report.applied_ids, json.string)),
            #("deferred_ids", json.array(report.deferred_ids, json.string)),
            #("truncated", json.bool(report.truncated)),
            #(
              "warnings",
              json.array(list.take(warnings, 100), fn(value) { value }),
            ),
          ]),
        ))
      }
    })
    use value <- result.try(case moving {
      True ->
        http_session_resource.encode(
          config.token,
          runtime.ledger(host),
          changed.0,
          100,
        )
        |> result.map(fn(value) {
          json.object([#("session", value), #("move", changed.1)])
        })
      False ->
        Ok(
          json.object([
            #("resource", http_configuration.resource(changed.0.configuration)),
            #(
              "application",
              json.object([
                #(
                  "desired_revision",
                  json.string(changed.0.composition.desired_revision),
                ),
                #(
                  "loaded_revision",
                  json.nullable(
                    changed.0.composition.loaded_revision,
                    json.string,
                  ),
                ),
                #("needs_reload", json.bool(changed.0.composition.needs_reload)),
              ]),
            ),
          ]),
        )
    })
    Ok(
      sdk_http_api.reply(200, value)
      |> response.set_header(
        "etag",
        http_configuration.etag(changed.0.configuration),
      ),
    )
  }
  http_api.answer(outcome)
}

pub fn fast_mode(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    case req.method {
      Get -> {
        use _ <- result.try(case bit_array.byte_size(req.body) {
          0 -> Ok(Nil)
          _ ->
            Error(sdk_http_api.invalid("GET fast-mode does not accept a body"))
        })
        use #(body, configuration) <- result.try(
          session.read_fast_resource(worker)
          |> result.map_error(refusal.unavailable),
        )
        Ok(
          sdk_http_api.reply(200, body)
          |> response.set_header("etag", http_configuration.etag(configuration)),
        )
      }
      Patch -> {
        // Fast mode changes how turns run and what they cost, so an ACP
        // session's editor owns it, as it owns the model.
        use _ <- result.try(http_acp.guard_unless_holder(registry, id, req))
        use state <- result.try(
          sdk_http_api.body(req, ["state"], {
            use state <- decode.field("state", decode.string)
            decode.success(state)
          })
          |> result.map_error(fn(_) {
            sdk_http_api.invalid("state must be on, off, or toggle")
          }),
        )
        use _ <- result.try(case state {
          "on" | "off" | "toggle" -> Ok(Nil)
          _ -> Error(sdk_http_api.invalid("state must be on, off, or toggle"))
        })
        use host <- result.try(
          registry.host(registry) |> result.map_error(refusal.failure),
        )
        use observed <- result.try(
          conversation.capture(runtime.ledger(host), id)
          |> result.map_error(refusal.failure),
        )
        use _ <- result.try(sdk_http_api.require_match(
          req,
          http_configuration.etag(observed.configuration),
        ))
        // Invert the configuration protected by If-Match, not a client-side
        // snapshot. The session owner checks this version again before saving.
        let enabled = case state {
          "on" -> True
          "off" -> False
          _ -> !observed.configuration.fast
        }
        let version =
          session_configuration.Version(
            observed.configuration.revision,
            observed.family.revision,
          )
        use _ <- result.try(
          session.change_configuration(
            worker,
            version,
            session_configuration.Patch(
              name: None,
              provider_profile: None,
              model: None,
              effort: None,
              fast: Some(enabled),
              cyber_access: None,
              context_window: None,
              pinned: None,
              archived: None,
              pin_before: None,
              selection: session_configuration.SelectionPatch(
                None,
                None,
                None,
                None,
              ),
              catalog_revision: None,
              persona: None,
              apply_persona_defaults: False,
              persona_snapshot: None,
            ),
            None,
          )
          |> result.map_error(refusal.failure),
        )
        use #(body, configuration) <- result.try(
          session.read_fast_resource(worker)
          |> result.map_error(refusal.unavailable),
        )
        Ok(
          sdk_http_api.reply(200, body)
          |> response.set_header("etag", http_configuration.etag(configuration)),
        )
      }
      _ -> Error(sdk_http_api.invalid("fast-mode supports GET and PATCH"))
    }
  }
  http_api.answer(outcome)
}

pub fn delete(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["scope", "family_revision"]),
    )
    let scope = list.key_find(parameters, "scope") |> result.unwrap("leaf")
    use _ <- result.try(case scope {
      "leaf" | "subtree" -> Ok(Nil)
      _ -> Error(sdk_http_api.invalid("scope must be leaf or subtree"))
    })
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use observed <- result.try(
      conversation.capture(runtime.ledger(host), id)
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(sdk_http_api.require_match(
      req,
      http_configuration.etag(observed.configuration),
    ))
    use _ <- result.try(
      case scope, list.key_find(parameters, "family_revision") {
        "subtree", Error(_) ->
          Error(sdk_http_api.invalid(
            "subtree deletion requires family_revision",
          ))
        _, Ok(revision) ->
          case
            revision
            == http_configuration.family_revision(observed.configuration)
          {
            True -> Ok(Nil)
            False -> Error(refusal.failure(refusal.FamilyChanged))
          }
        _, _ -> Ok(Nil)
      },
    )
    use deleted <- result.try(
      session_deletion.execute(
        host,
        config.home,
        family.DeletionRequest(
          id,
          observed.configuration.revision,
          observed.family.revision,
          scope == "subtree",
        ),
        fn(deleted) { process.send(registry, SessionDeleted(deleted)) },
      )
      |> result.map_error(refusal.failure),
    )
    list.each(deleted.deleted_ids, acp_attachments.forget)
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #(
          "state",
          json.string(case deleted.remaining_count {
            0 -> "complete"
            _ -> "partial"
          }),
        ),
        #("deleted_count", json.int(deleted.deleted_count)),
        #("remaining_count", json.int(deleted.remaining_count)),
        #("deleted_ids", json.array(deleted.deleted_ids, json.string)),
        #(
          "remaining",
          json.array(deleted.remaining, fn(item) {
            json.object([
              #("id", json.string(item.0)),
              #("reason", sdk_http_api.reason("deletion_failed", item.1)),
            ])
          }),
        ),
        #("truncated", json.bool(deleted.truncated)),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// The window a session compacts against: its own, else its model's.
pub fn context_window(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use window <- result.try(
      session.read_compact_at(worker) |> result.map_error(refusal.unavailable),
    )
    Ok(sdk_http_api.reply(200, window))
  }
  http_api.answer(outcome)
}

pub fn media(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    shaken(registry, id, [])
  })
}

pub fn shake(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use media <- result.try(
      sdk_http_api.body(req, ["media"], {
        use media <- decode.field(
          "media",
          sdk_http_api.bounded_string(4096, True),
        )
        decode.success(media)
      }),
    )
    shaken(
      registry,
      id,
      media
        |> string.replace(",", " ")
        |> string.split(" ")
        |> list.filter(fn(word) { word != "" }),
    )
  })
}

fn shaken(
  registry: Subject(Message),
  id: String,
  selectors: List(String),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use host <- result.try(
    registry.host(registry) |> result.map_error(refusal.failure),
  )
  use _ <- result.try(
    session_lookup.info(storage.host(runtime.ledger(host)), id)
    |> result.map_error(refusal.failure),
  )
  use worker <- result.try(
    registry.lookup(registry, id) |> result.map_error(refusal.failure),
  )
  session.shake(worker, selectors)
  |> result.map(sdk_http_api.reply(200, _))
  |> result.map_error(fn(reason) {
    sdk_http_api.Failure(409, "shake_refused", reason)
  })
}

/// Cut a session back to before a user message. The removed tail stays in an
/// archived session of its own, named in the answer.
pub fn rewind(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use #(checkpoint, wanted) <- result.try(
      sdk_http_api.body(req, ["checkpoint_id", "summary"], {
        use checkpoint <- decode.field(
          "checkpoint_id",
          sdk_http_api.bounded_string(512, True),
        )
        use wanted <- decode.optional_field(
          "summary",
          None,
          decode.optional(
            sdk_http_api.object(["instructions"], {
              decode.optional_field(
                "instructions",
                None,
                decode.optional(sdk_http_api.bounded_string(4096, False)),
                decode.success,
              )
            }),
          ),
        )
        decode.success(#(checkpoint, wanted))
      }),
    )
    use checkpoint <- result.try(
      int.parse(checkpoint)
      |> result.replace_error(refusal.failure(refusal.CheckpointNotFound)),
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use summary <- result.try(case wanted {
      None -> Ok(None)
      Some(instructions) ->
        session.summarize_tail(worker, checkpoint, instructions)
        |> result.map(Some)
        |> result.map_error(summary_failure)
    })
    use rewound <- result.try(
      session.rewind(worker, mail.new_id(), checkpoint, summary)
      |> result.map_error(refusal.failure),
    )
    registry.adopt(registry, rewound.archive_id)
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("archive_session_id", json.string(rewound.archive_id)),
        #("input", json.nullable(rewound.input, json.string)),
        #("summary", json.nullable(summary, fn(done) { json.string(done.0) })),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// A summary that could not be written leaves the session as it was; what the
/// model said is the reason.
fn summary_failure(error: Refusal) -> sdk_http_api.Failure {
  case error {
    refusal.Busy(_) | refusal.CheckpointNotFound -> refusal.failure(error)
    _ ->
      sdk_http_api.Failure(
        502,
        "rewind_summary_failed",
        sdk_http_api.scalar_prefix(refusal.explain(error), 512),
      )
  }
}

pub fn upgrade(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use report <- result.try(
      session.upgrade_kernel(worker) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #(
          "old_build",
          json.nullable(
            option.then(report.old, fn(value) { value.build }),
            json.string,
          ),
        ),
        #(
          "new_build",
          json.nullable(
            option.then(report.new, fn(value) { value.build }),
            json.string,
          ),
        ),
        #("state", json.string(report.state)),
        #(
          "old_kernel_id",
          json.nullable(
            option.map(report.old, fn(value) { value.instance_id }),
            json.string,
          ),
        ),
        #(
          "new_kernel_id",
          json.nullable(
            option.map(report.new, fn(value) { value.instance_id }),
            json.string,
          ),
        ),
        #(
          "stopped_jobs",
          json.array(report.stopped_jobs, fn(id) {
            json.object([
              #("id", json.string(id)),
              #(
                "reason",
                sdk_http_api.reason(
                  "kernel_upgrade",
                  "the previous kernel was stopped during upgrade",
                ),
              ),
            ])
          }),
        ),
        #(
          "warnings",
          json.array(list.take(report.warnings, 200), sdk_http_api.reason(
            "kernel_upgrade_warning",
            _,
          )),
        ),
        #(
          "failure",
          json.nullable(report.failure, sdk_http_api.reason(
            "kernel_upgrade_failed",
            _,
          )),
        ),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// Replaces the session's kernel with an empty one, stopping the running turn
/// first; the reply waits until the old kernel has stopped.
pub fn restart(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use report <- result.try(
      session.restart_kernel(worker, None)
      |> result.map_error(fn(reason) {
        sdk_http_api.Failure(
          503,
          "kernel_restart_failed",
          sdk_http_api.scalar_prefix(reason, 512),
        )
      }),
    )
    Ok(sdk_http_api.reply(200, session.kernel_restart_json(report)))
  }
  http_api.answer(outcome)
}

pub fn compaction(
  registry: Subject(Message),
  id: String,
  action_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(http_acp.guard_unless_holder(registry, id, req))
    case req.method {
      http.Get -> {
        use receipt <- result.try(
          operations.lookup(runtime.ledger(host), action_id)
          |> result.map_error(refusal.unavailable),
        )
        case receipt {
          Some(receipt)
            if receipt.operation.kind == operations.Recorded("compaction")
            && receipt.operation.target == id
          -> Ok(sdk_http_api.raw(200, receipt.response))
          _ -> {
            use _ <- result.try(
              operations.validate_id(action_id, usage.now())
              |> result.map_error(refusal.failure),
            )
            Error(sdk_http_api.Failure(
              404,
              "compaction_unknown",
              "compaction receipt not found",
            ))
          }
        }
      }
      _ -> {
        use strategy <- result.try(
          sdk_http_api.body(req, ["strategy"], {
            decode.optional_field(
              "strategy",
              None,
              decode.map(sdk_http_api.bounded_string(256, True), Some),
              decode.success,
            )
          }),
        )
        // Check retained identity before mutable admission, including deletion.
        let intent = compaction_action.request(action_id, id, strategy)
        use previous <- result.try(
          operations.check(runtime.ledger(host), intent)
          |> result.map_error(refusal.failure),
        )
        use receipt <- result.try(case previous {
          Some(receipt) -> Ok(receipt)
          None -> {
            use worker <- result.try(
              registry.lookup(registry, id) |> result.map_error(refusal.failure),
            )
            session.admit_compaction(worker, action_id, strategy)
            |> result.map_error(refusal.failure)
          }
        })
        Ok(sdk_http_api.raw(receipt.http_status, receipt.response))
      }
    }
  }
  http_api.answer(outcome)
}

pub fn reload(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  reload_personas: fn(String) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use target <- result.try(sdk_http_api.body(
      req,
      ["target"],
      decode.optional_field("target", "both", decode.string, decode.success),
    ))
    use _ <- result.try(
      case list.contains(["session", "models", "both", "personas"], target) {
        True -> Ok(Nil)
        False ->
          Error(sdk_http_api.invalid(
            "reload target must be session, models, both or personas",
          ))
      },
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use row <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    case target {
      "personas" -> Ok(reload_personas(row.cwd))
      _ -> {
        use session_result <- result.try(case target {
          "models" -> Ok(json.null())
          _ -> {
            use worker <- result.try(
              registry.lookup(registry, id)
              |> result.map_error(refusal.failure),
            )
            let changed = session.reload(worker)
            let observed = runtime.observe_loaded(host, id, waiting: 5000)
            let loaded_revision = case changed {
              Ok(value) -> value.loaded_revision
              Error(_) ->
                observed
                |> result.map(fn(value) { value.loaded_revision })
                |> result.unwrap(None)
            }
            let kernel =
              observed
              |> result.map(fn(value) { value.kernel })
              |> result.unwrap(None)
            let warnings = case changed {
              Ok(value) ->
                list.append(value.warnings, case observed {
                  Ok(_) -> []
                  Error(reason) -> [
                    "reloaded, but kernel observation failed: " <> reason,
                  ]
                })
              Error(_) -> []
            }
            Ok(
              json.object([
                #(
                  "state",
                  json.string(case changed {
                    Ok(_) -> "applied"
                    Error(_) -> "failed"
                  }),
                ),
                #(
                  "loaded_revision",
                  json.nullable(loaded_revision, json.string),
                ),
                #(
                  "restart_required",
                  json.bool(
                    option.map(kernel, fn(kernel) { kernel.stale != None })
                    |> option.unwrap(False),
                  ),
                ),
                #(
                  "warnings",
                  json.array(list.take(warnings, 100), sdk_http_api.reason(
                    "reload_warning",
                    _,
                  )),
                ),
                #("failure", case changed {
                  Ok(_) -> json.null()
                  Error(reason) ->
                    sdk_http_api.reason("session_reload_failed", reason)
                }),
              ]),
            )
          }
        })
        use models <- result.try(case target {
          "session" -> Ok([])
          _ ->
            runtime.reload_catalogs(host, id)
            |> result.map_error(refusal.unavailable)
        })
        let cache_policy = case target {
          "session" -> json.null()
          _ -> {
            let reloaded = cache_ttl.reload()
            json.object([
              #(
                "state",
                json.string(case reloaded {
                  Ok(_) -> "refreshed"
                  Error(_) -> "failed"
                }),
              ),
              #("failure", case reloaded {
                Ok(_) -> json.null()
                Error(reason) ->
                  sdk_http_api.reason("cache_policy_reload_failed", reason)
              }),
            ])
          }
        }
        Ok(sdk_http_api.reply(
          200,
          json.object([
            #("session", session_result),
            #("cache_policy", cache_policy),
            #(
              "models",
              json.array(list.take(models, 200), fn(model) {
                json.object([
                  #("provider", json.string(model.0)),
                  #(
                    "state",
                    json.string(case model.1 {
                      Ok(_) -> "refreshed"
                      Error(_) -> "failed"
                    }),
                  ),
                  #("observed_at", case model.1 {
                    Ok(_) -> http_wire.timestamp(usage.now())
                    Error(_) -> json.null()
                  }),
                  #("failure", case model.1 {
                    Ok(_) -> json.null()
                    Error(reason) ->
                      sdk_http_api.reason("model_reload_failed", reason)
                  }),
                ])
              }),
            ),
          ]),
        ))
      }
    }
  }
  http_api.answer(outcome)
}

fn apply_move_members(
  registry: Subject(Message),
  ledger: store.Store,
  move_id: String,
  after: Option(String),
  warnings: List(json.Json),
) -> Result(List(json.Json), sdk_http_api.Failure) {
  use members <- result.try(
    session_workspace.pending_members(ledger, move_id, after, 200)
    |> result.map_error(refusal.unavailable),
  )
  let warnings =
    list.fold(members, warnings, fn(warnings, id) {
      let applied = {
        use existing <- result.try(
          registry.existing(registry, id) |> result.map_error(refusal.explain),
        )
        case existing {
          None -> Ok(False)
          Some(existing) -> session.apply_workspace(existing)
        }
      }
      case applied {
        Error(reason) ->
          list.take(
            [sdk_http_api.reason("workspace_deferred", reason), ..warnings],
            100,
          )
        _ -> warnings
      }
    })
  case list.length(members) == 200 {
    False -> Ok(warnings)
    True ->
      apply_move_members(
        registry,
        ledger,
        move_id,
        list.last(members) |> option.from_result,
        warnings,
      )
  }
}

pub fn retitle(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session.generate_title(worker) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([#("message", json.string("Generating a session name."))]),
    ))
  }
  http_api.answer(outcome)
}

fn resolve_side_creation(
  registry: Subject(Message),
  ledger: store.Store,
  id: String,
  intent: session_creation.Intent,
) -> Result(
  #(session_creation.Intent, Option(session.Session)),
  sdk_http_api.Failure,
) {
  case intent {
    session_creation.SideQuestionSession(source, question, name, _) -> {
      use _ <- result.try(case operations.validate_id(id, usage.now()) {
        Ok(_) -> Ok(Nil)
        Error(reason) -> {
          use receipt <- result.try(
            operations.lookup(ledger, id)
            |> result.map_error(refusal.unavailable),
          )
          use record <- result.try(
            conversation.creation(ledger, id)
            |> result.map_error(refusal.unavailable),
          )
          case receipt, record {
            Some(_), _ | _, Some(_) -> Ok(Nil)
            _, _ -> Error(refusal.failure(reason))
          }
        }
      })
      use owner <- result.try(
        registry.existing(registry, source)
        |> result.map_error(refusal.failure),
      )
      let claim = case owner {
        Some(worker) -> session.claim_side_continuation(worker, question, id)
        None -> Error(side_question.NotFound)
      }
      case claim {
        Ok(promotion) ->
          Ok(#(
            session_creation.SideQuestionSession(
              source,
              question,
              name,
              Some(promotion),
            ),
            owner,
          ))
        Error(reason) -> {
          // Retained identity decisions must remain readable after the exchange is gone.
          use receipt <- result.try(
            operations.lookup(ledger, id)
            |> result.map_error(refusal.unavailable),
          )
          use record <- result.try(
            conversation.creation(ledger, id)
            |> result.map_error(refusal.unavailable),
          )
          case record, receipt {
            Some(_), _ | _, Some(_) -> Ok(#(intent, None))
            _, _ -> Error(http_side_questions.failure(reason))
          }
        }
      }
    }
    _ -> Ok(#(intent, None))
  }
}
