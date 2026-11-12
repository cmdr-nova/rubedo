//// Bedrock's preview latency-optimized inference, not Anthropic speed or
//// generic Priority. Exact US system profiles and conservative region table:
//// https://docs.aws.amazon.com/bedrock/latest/userguide/latency-optimized-inference.html
//// Checked 2026-10-30. IAM/model access and served latency remain upstream checks.

import albedo/harness/extensions/bedrock/wire
import albedo/harness/sdk/extension
import albedo/openai_api/types
import gleam/option.{Some}

const source =
  "https://docs.aws.amazon.com/bedrock/latest/userguide/latency-optimized-inference.html (documented preview model/region support; AWS enforces account access and may serve standard latency at quota)"

pub fn capability(base_url: String, model: String) -> extension.FastMode {
  case wire.target(base_url) {
    Ok(#(_, region, "bedrock")) -> {
      let supported = case model, region {
        "us.anthropic.claude-3-5-haiku-20241022-v1:0", "us-east-2"
        | "us.anthropic.claude-3-5-haiku-20241022-v1:0", "us-west-2"
        | "us.meta.llama3-1-70b-instruct-v1:0", "us-east-2"
        | "us.meta.llama3-1-70b-instruct-v1:0", "us-west-2"
        | "us.meta.llama3-1-405b-instruct-v1:0", "us-east-2"
        | "us.amazon.nova-pro-v1:0", "us-east-1"
        | "us.amazon.nova-pro-v1:0", "us-east-2"
        -> True
        _, _ -> False
      }
      case supported {
        True -> extension.FastAvailable("optimized", source)
        False ->
          extension.FastUnavailable(
            "Bedrock latency optimization requires a documented US cross-region profile and supported source region; arbitrary model or application-profile ARNs are not verified",
          )
      }
    }
    _ ->
      extension.FastUnavailable(
        "Bedrock fast mode requires a bedrock-runtime Converse endpoint; no Messages or Mantle fast mapping is implemented",
      )
  }
}

/// Validate before signing, refreshing credentials, or sending a request.
pub fn validate(
  base_url: String,
  request: types.Request,
  enabled: Bool,
) -> Result(Nil, types.Error) {
  case enabled {
    False -> Ok(Nil)
    True -> {
      case capability(base_url, request.model) {
        extension.FastAvailable(_, _) -> {
          case request.model, request.max_output_tokens {
            // AWS documents a total input+output ceiling of 11K, but this
            // request has no exact provider token count. Never advertise a
            // request known to exceed it; AWS checks the combined count.
            "us.meta.llama3-1-405b-instruct-v1:0", Some(tokens)
              if tokens > 11_000
            ->
              Error(types.InvalidRequest(
                "Bedrock optimized Llama 3.1 405B supports at most 11K total input/output tokens",
              ))
            _, _ -> Ok(Nil)
          }
        }
        extension.FastUnavailable(reason) | extension.FastUnknown(reason) ->
          Error(types.InvalidRequest("fast mode unavailable: " <> reason))
      }
    }
  }
}
