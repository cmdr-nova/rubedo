//// An OpenAI-compatible endpoint over every saved profile. Each request
//// carries its conversation, which is projected onto the profile's upstream
//// and streamed back as Chat Completions. The one state kept between
//// requests is each tool-calling turn's native output (`turns`), saved under
//// a token its first call id carries, so a later request replays it.

import albedo_clock

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_env
import albedo_env/log
import albedo_ext_proxy/chat
import albedo_ext_proxy/generated/sql/turns_sql
import albedo_ext_proxy/transfer
import albedo_ext_proxy/turns
import albedo_model as types
import albedo_model/refusal
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/http_api
import albedo_sdk/network_context
import albedo_sdk/profiles as configuration
import albedo_sdk/projection
import albedo_sdk/python_repair
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{type Method, Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/json.{type Json}
import gleam/list
import gleam/option
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri
import mist

pub fn extension() -> extension.Extension {
  extension.Extension(
    "proxy",
    "OpenAI-compatible Chat Completions at /extensions/proxy/v1 for every saved provider profile",
    [],
    [
      extension.ServicePlugin(extension.Service(admission, handle)),
      extension.TransferPlugin(transfer.adapter()),
    ],
    extension.schema_initialise(turns_sql.initialise_schema),
    tables: turns.tables,
    uses:,
  )
}

fn admission(path: List(String), method: Method) -> extension.Admission {
  let authorization = case allow_anonymous() {
    True -> extension.LocalAccess
    False -> extension.DaemonToken
  }
  case method, path {
    Get, ["v1", "models", ..] -> extension.RelayAdmission(authorization, 65_536)
    Post, ["v1", "chat", "completions"] ->
      extension.RelayAdmission(authorization, 32_000_000)
    _, _ -> extension.Admission(extension.DaemonToken, 65_536)
  }
}

fn allow_anonymous() -> Bool {
  albedo_env.get("ALBEDO_PROXY_ALLOW_ANONYMOUS") == "1"
}

fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case http_api.parameters(req, []) {
    Error(failure) -> respond(failure.status, chat.error(failure.detail))
    Ok(_) -> dispatch(daemon, path, req, live)
  }
}

fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case req.method, path {
    Get, ["v1", "models"] ->
      case models(daemon) {
        Ok(value) -> respond(200, value)
        Error(message) -> respond(503, chat.error(message))
      }
    Get, ["v1", "models", first, ..rest] ->
      case lookup(daemon, string.join([first, ..rest], "/")) {
        Ok(value) -> respond(200, value)
        Error(message) -> respond(404, chat.error(message))
      }
    Post, ["v1", "chat", "completions"] -> handle_completions(daemon, req, live)
    _, ["v1", "models", ..] | _, ["v1", "chat", "completions"] ->
      respond(405, chat.error("method not allowed"))
    _, _ -> respond(404, chat.error("no such proxy route"))
  }
}

fn handle_completions(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let decoded =
    http_api.json_body(req)
    |> result.try(fn(raw) {
      decode.run(raw, chat.request_decoder())
      |> result.map_error(fn(errors) {
        let fields =
          list.map(errors, fn(error) { string.join(error.path, ".") })
        http_api.invalid(
          "invalid request fields: " <> string.join(fields, ", "),
        )
      })
    })
  case decoded {
    Error(failure) -> respond(failure.status, chat.error(failure.detail))
    Ok(fields) ->
      case chat.from_fields(fields) {
        Error(message) -> respond(400, chat.error(message))
        Ok(completion) -> complete(daemon, live, completion)
      }
  }
}

/// A profile with its own endpoint lists only its saved model: models.dev
/// can only guess what an arbitrary endpoint serves. Every other profile
/// lists its provider's catalog, or its saved model until one is cached.
///
/// Listing only helps clients choose: any `<profile>/<model>` is requested
/// as given. Each entry names the efforts its model takes under a
/// nonstandard `efforts` field, and the input modalities a catalog lists for
/// it under OpenRouter's `architecture`. Profiles that cannot be used are named
/// under a nonstandard `errors` field, which clients ignore, instead of failing
/// the list.
fn models(daemon: extension.Daemon) -> Result(Json, String) {
  use #(available, saved) <- result.try(
    configuration.profiles_with_settings(daemon.home)
    |> result.map_error(configuration.explain),
  )
  let #(usable, broken) = result.partition(available)
  let #(profiles, errors) = #(
    list.reverse(usable),
    list.take(list.reverse(broken), 200),
  )
  let efforts = daemon.efforts(option.Some(saved))
  let info = daemon.model_info(option.Some(saved))
  let limits = listed_limits(daemon)
  let ids =
    list.flat_map(profiles, fn(profile) {
      let endpoint =
        dict.get(saved, profile.name)
        |> result.try(fn(settings) {
          decode.run(
            settings,
            decode.optional_field("baseUrl", "", decode.string, decode.success),
          )
          |> result.replace_error(Nil)
        })
        |> result.unwrap("")
        |> extension.clean_endpoint
      let catalog = case endpoint {
        option.None -> daemon.models(profile.extension, option.None)
        option.Some(_) -> []
      }
      case catalog {
        [] -> [profile.model]
        models -> models
      }
      |> list.map(entry(efforts, info, limits, profile, _))
    })
  let fields = [
    #("object", json.string("list")),
    #("data", json.preprocessed_array(ids)),
  ]
  Ok(
    json.object(case errors {
      [] -> fields
      errors ->
        list.append(fields, [
          #(
            "errors",
            json.array(errors, fn(pair) {
              json.object([
                #("profile", json.string(pair.0)),
                #(
                  "message",
                  json.string(http_api.scalar_prefix(
                    configuration.explain(pair.1),
                    4096,
                  )),
                ),
              ])
            }),
          ),
        ])
    }),
  )
}

/// The listing's entry for one `<profile>/<model>` id, or for a bare profile
/// name its saved model, whether or not the catalog lists the model.
fn lookup(daemon: extension.Daemon, id: String) -> Result(Json, String) {
  let id = uri.percent_decode(id) |> result.unwrap(id)
  let #(name, model) = string.split_once(id, "/") |> result.unwrap(#(id, ""))
  use profile <- result.map(
    configuration.named(daemon.home, name)
    |> result.replace_error("unknown model " <> id),
  )
  entry(
    daemon.efforts(option.None),
    daemon.model_info(option.None),
    listed_limits(daemon),
    profile,
    case model {
      "" -> profile.model
      model -> model
    },
  )
}

/// Leaves out `architecture` for a model no catalog lists modalities for, or
/// whose upstream does not resolve, so clients keep their own fallback.
fn entry(
  efforts: fn(String, String) -> List(types.Effort),
  info: fn(String, String) -> option.Option(extension.ModelInfo),
  limits: fn(String, String) -> Result(types.ImageLimits, String),
  profile: configuration.Provider,
  model: String,
) -> Json {
  let fields = [
    #("id", json.string(profile.name <> "/" <> model)),
    #("object", json.string("model")),
    #("created", json.int(0)),
    #("owned_by", json.string(profile.extension)),
    #(
      "efforts",
      json.array(efforts(profile.name, model), fn(effort) {
        json.string(types.effort_name(effort))
      }),
    ),
  ]
  let inputs = case info(profile.name, model) {
    option.Some(extension.ModelInfo(input_modalities: [_, ..] as inputs, ..)) ->
      limits(profile.name, model) |> result.map(carried(inputs, _))
    _ -> Error("no catalog lists the model's inputs")
  }
  json.object(case inputs {
    Ok(inputs) ->
      list.append(fields, [
        #(
          "architecture",
          json.object([
            #("input_modalities", json.array(inputs, json.string)),
            #("output_modalities", json.array(["text"], json.string)),
          ]),
        ),
      ])
    Error(_) -> fields
  })
}

/// What each `<profile>/<model>` route takes, as a completion resolves it.
fn listed_limits(
  daemon: extension.Daemon,
) -> fn(String, String) -> Result(types.ImageLimits, String) {
  fn(profile, model) {
    daemon.upstream(profile, model, conversation("models"))
    |> result.map(fn(upstream) { upstream.images })
  }
}

/// The catalog's `inputs` a client can send through the proxy to a route
/// with `limits`: pictures unless the route refuses them, and audio when it
/// carries a format Chat Completions `input_audio` names. The proxy takes no
/// video or files.
fn carried(inputs: List(String), limits: types.ImageLimits) -> List(String) {
  list.filter(inputs, fn(input) {
    case input {
      "text" -> True
      "image" -> limits.max_images != option.Some(0)
      "audio" -> list.any(types.chat_audio, list.contains(limits.media, _))
      _ -> False
    }
  })
}

fn complete(
  daemon: extension.Daemon,
  req: request.Request(mist.Connection),
  completion: chat.Completion,
) -> response.Response(mist.ResponseData) {
  let resolved = {
    use profiles <- result.try(
      configuration.profiles(daemon.home)
      |> result.map_error(configuration.explain),
    )
    use profile <- result.try(
      list.find_map(profiles, fn(profile) {
        case profile {
          Ok(profile) if profile.name == completion.profile -> Ok(Ok(profile))
          Error(#(name, reason)) if name == completion.profile ->
            Ok(Error(
              completion.profile <> ": " <> configuration.explain(reason),
            ))
          _ -> Error(Nil)
        }
      })
      |> result.replace_error("unknown model " <> completion.requested)
      |> result.flatten,
    )
    let model = case completion.model {
      "" -> profile.model
      model -> model
    }
    use _ <- result.try(chat.check_effort(
      model,
      completion.request.options.effort,
      daemon.efforts(option.None)(profile.name, model),
    ))
    use upstream <- result.try(daemon.upstream(
      profile.name,
      model,
      conversation(completion.conversation),
    ))
    // Carried turns replay verbatim only to the profile that produced them.
    // Projection takes and returns history newest first.
    let #(history, lost) =
      chat.tokens(completion)
      |> turns.load(daemon.storage, _, albedo_clock.system_seconds())
      |> chat.history(completion, _)
    list.each(lost, fn(lost) {
      log.warning("proxy replays a turn portably: " <> chat.describe_lost(lost))
    })
    use input <- result.map(
      history
      |> list.reverse
      |> projection.for_model(
        profile.name,
        upstream.protocol,
        python_repair.replay_item,
      )
      |> result.map(list.reverse),
    )
    #(
      profile.name,
      upstream,
      types.Request(..completion.request, model: model, input: input),
    )
  }
  let reply =
    chat.Reply(
      chat.id(ids.unique_int()),
      albedo_clock.system_seconds(),
      completion.requested,
    )
  let token = chat.token()
  case resolved, completion.stream {
    Error(message), _ -> respond(400, chat.error(message))
    Ok(#(profile, upstream, request)), False ->
      case upstream.stream(request, fn(_) { types.Continue }) {
        Ok(turn) -> {
          case turn.tool_calls {
            [] -> Nil
            _ -> save(daemon, token, turn, profile, upstream.protocol)
          }
          respond(200, chat.completion(reply, chat.carrying(turn, token)))
        }
        Error(error) -> respond(502, chat.error(describe(upstream, error)))
      }
    Ok(#(profile, upstream, request)), True ->
      stream(
        daemon,
        req,
        Streaming(profile, upstream, reply, token, completion.include_usage),
        request,
      )
  }
}

/// Saves the turn a reply's token names, before the client can echo it.
fn save(
  daemon: extension.Daemon,
  token: String,
  turn: types.Turn,
  profile: String,
  protocol: types.Protocol,
) -> Nil {
  let state = chat.state(turn, profile, protocol)
  case turns.save(daemon.storage, token, state, albedo_clock.system_seconds()) {
    Ok(Nil) -> Nil
    Error(reason) ->
      log.warning("proxy could not save turn " <> token <> ": " <> reason)
  }
}

/// What a streamed reply answers with, and how.
type Streaming {
  Streaming(
    profile: String,
    upstream: extension.Upstream,
    reply: chat.Reply,
    token: String,
    include_usage: Bool,
  )
}

type Out {
  Chunk(Json)
  Streamed(types.Event)
  Finished(types.Turn)
  Failed(Json)
}

/// The worker streams the upstream's events to the connection's actor, which
/// keeps what the reply has sent of its calls and settles the turn.
fn stream(
  daemon: extension.Daemon,
  req: request.Request(mist.Connection),
  streaming: Streaming,
  request: types.Request,
) -> response.Response(mist.ResponseData) {
  let Streaming(_, upstream, reply, token, _) = streaming
  mist.server_sent_events(
    req,
    response.new(200) |> response.set_header("cache-control", "no-cache"),
    fn(self) {
      start_stream(self, upstream, reply, request)
      chat.calls(token)
    },
    fn(calls, message, connection) {
      stream_message(daemon, streaming, calls, message, connection)
    },
  )
}

fn start_stream(
  self: process.Subject(Out),
  upstream: extension.Upstream,
  reply: chat.Reply,
  request: types.Request,
) -> process.Pid {
  let sink = process.self()
  let worker =
    network_context.spawn(fn() {
      process.send(self, Chunk(chat.opening(reply)))
      let outcome =
        upstream.stream(request, fn(event) {
          process.send(self, Streamed(event))
          types.Continue
        })
      case outcome {
        Ok(turn) -> process.send(self, Finished(turn))
        Error(error) ->
          process.send(self, Failed(chat.error(describe(upstream, error))))
      }
    })
  network_context.spawn_unlinked(fn() {
    let selector =
      process.new_selector()
      |> process.select_specific_monitor(process.monitor(sink), fn(_) { True })
      |> process.select_specific_monitor(process.monitor(worker), fn(_) {
        False
      })
    case process.selector_receive_forever(selector) {
      True -> process.kill(worker)
      False -> Nil
    }
  })
}

fn stream_message(
  daemon: extension.Daemon,
  streaming: Streaming,
  calls: chat.Calls,
  message: Out,
  connection: mist.SSEConnection,
) -> actor.Next(chat.Calls, Out) {
  let Streaming(profile, upstream, reply, token, include_usage) = streaming
  case message {
    Chunk(value) -> emit(connection, [value], fn() { actor.continue(calls) })
    Streamed(event) ->
      case chat.delta(reply, calls, event) {
        #(calls, option.Some(value)) ->
          emit(connection, [value], fn() { actor.continue(calls) })
        #(calls, option.None) -> actor.continue(calls)
      }
    Finished(turn) -> {
      let #(calls, chunks) = chat.closing(reply, calls, turn, include_usage)
      case chat.carries(calls) {
        True -> save(daemon, token, turn, profile, upstream.protocol)
        False -> Nil
      }
      emit(connection, chunks, fn() { done(connection) })
    }
    Failed(value) -> emit(connection, [value], fn() { done(connection) })
  }
}

/// Sends `values` in order, then goes on as `next` says, or stops at the
/// first the client did not take.
fn emit(
  connection: mist.SSEConnection,
  values: List(Json),
  next: fn() -> actor.Next(state, message),
) -> actor.Next(state, message) {
  case
    list.try_each(values, fn(value) {
      mist.send_event(connection, mist.event(json.to_string_tree(value)))
    })
  {
    Ok(Nil) -> next()
    Error(_) -> actor.stop()
  }
}

/// Ends the stream with `[DONE]`.
fn done(connection: mist.SSEConnection) -> actor.Next(state, message) {
  let _sent =
    mist.send_event(connection, mist.event(string_tree.from_string("[DONE]")))
  actor.stop()
}

fn describe(upstream: extension.Upstream, error: types.Error) -> String {
  upstream.explain(error)
  |> option.lazy_unwrap(fn() { refusal.describe(error) })
}

fn respond(status: Int, value: Json) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(
    value |> json.to_string_tree |> bytes_tree.from_string_tree,
  ))
}

/// `proxy-` and the first 12 bytes of the seed's SHA-256 as lowercase hex.
/// providers may key small metadata on this id, not history
pub fn conversation(seed: String) -> String {
  let hashed = digest.sha256(<<seed:utf8>>)
  let head = case hashed {
    <<prefix:bytes-size(12), _:bytes>> -> prefix
    _ -> hashed
  }
  "proxy-" <> digest.hex(head)
}

/// The host capabilities this extension uses: it lists models and efforts and
/// forwards requests to a profile's upstream.
const uses = [capability.Models, capability.Upstream]
