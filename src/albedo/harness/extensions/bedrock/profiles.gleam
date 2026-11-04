//// Inference profile ARNs and the catalogued model behind each. A foundation
//// model ARN and a system inference profile ARN name their model; an
//// application inference profile ARN names none, so GetInferenceProfile
//// resolves it once and the answer is kept in
//// `$ALBEDO_HOME/bedrock-inference-profiles.json`.

import albedo/harness/extensions/bedrock/converse_wire
import albedo/harness/extensions/bedrock/sigv4
import albedo/harness/extensions/bedrock/wire
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The id models.dev's `amazon-bedrock` namespace lists `model` under: a
/// foundation model ARN's model, a system inference profile ARN's profile
/// id, the model an application inference profile resolved to, or a plain
/// id as it is.
pub fn catalogued_id(home: String, model: String) -> Option(String) {
  case arn(model) {
    Error(Nil) -> Some(model)
    Ok(Arn(resource: "foundation-model", id:, ..))
    | Ok(Arn(resource: "inference-profile", id:, ..)) -> Some(id)
    Ok(Arn(resource: "application-inference-profile", ..)) ->
      saved(home, model) |> option.from_result
    Ok(_) -> None
  }
}

/// Resolves `model` when it is an application inference profile not yet
/// resolved. AWS requires `bedrock:GetInferenceProfile` to invoke one, so the
/// credentials that invoke it may ask; `auth` is called only then. A failure
/// leaves it unresolved and is not asked again for ten minutes.
pub fn resolve(
  home: String,
  model: String,
  auth: fn() -> Result(wire.Auth, String),
  now: Int,
) -> Nil {
  case arn(model), saved(home, model) {
    Ok(Arn(resource: "application-inference-profile", partition:, region:, ..)),
      Error(Nil)
    -> {
      case recently_failed(model) {
        True -> Nil
        False ->
          case
            auth()
            |> result.replace_error(Nil)
            |> result.try(ask(model, partition, region, _, now))
          {
            Ok(id) -> save(home, model, id)
            Error(Nil) -> failed(model)
          }
      }
    }
    _, _ -> Nil
  }
}

type Arn {
  Arn(partition: String, region: String, resource: String, id: String)
}

fn arn(model: String) -> Result(Arn, Nil) {
  case string.split(model, ":") {
    ["arn", partition, "bedrock", region, _account, resource, ..version] -> {
      use #(kind, id) <- result.try(string.split_once(
        string.join([resource, ..version], ":"),
        "/",
      ))
      Ok(Arn(partition, region, kind, id))
    }
    _ -> Error(Nil)
  }
}

/// GetInferenceProfile on the control plane, answered with the foundation
/// model its first route invokes.
fn ask(
  model: String,
  partition: String,
  region: String,
  auth: wire.Auth,
  now: Int,
) -> Result(String, Nil) {
  let host =
    "bedrock."
    <> region
    <> case partition {
      "aws-cn" -> ".amazonaws.com.cn"
      _ -> ".amazonaws.com"
    }
  let path = "/inference-profiles/" <> converse_wire.path_segment(model)
  let headers = case auth {
    wire.Bearer(key) -> [#("authorization", "Bearer " <> key)]
    wire.SigV4(credentials) ->
      sigv4.get_headers_for_path(
        credentials,
        region,
        "bedrock",
        host,
        now,
        path,
      )
  }
  use #(status, _, body) <- result.try(
    http_get("https://" <> host <> path, headers, 10_000, 5000)
    |> result.replace_error(Nil),
  )
  use <- bool.guard(status != 200, Error(Nil))
  use text <- result.try(bit_array.to_string(body))
  use arns <- result.try(
    json.parse(
      text,
      decode.at(["models"], decode.list(decode.at(["modelArn"], decode.string))),
    )
    |> result.replace_error(Nil),
  )
  use first <- result.try(list.first(arns))
  case arn(first) {
    Ok(Arn(resource: "foundation-model", id:, ..)) -> Ok(id)
    _ -> Error(Nil)
  }
}

@external(erlang, "albedo_http", "get")
fn http_get(
  url: String,
  headers: List(#(String, String)),
  timeout: Int,
  connect: Int,
) -> Result(#(Int, Dynamic, BitArray), Dynamic)

@external(erlang, "albedo_bedrock_profiles", "saved")
fn saved(home: String, arn: String) -> Result(String, Nil)

@external(erlang, "albedo_bedrock_profiles", "save")
fn save(home: String, arn: String, model: String) -> Nil

@external(erlang, "albedo_bedrock_profiles", "recently_failed")
fn recently_failed(arn: String) -> Bool

@external(erlang, "albedo_bedrock_profiles", "failed")
fn failed(arn: String) -> Nil
