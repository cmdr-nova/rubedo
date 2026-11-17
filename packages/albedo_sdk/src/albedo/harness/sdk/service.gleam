//// Shared HTTP handling for extension services.

import albedo/harness/sdk/extension
import albedo/harness/sdk/http_api
import gleam/http/request
import gleam/http/response
import gleam/result
import mist

/// A buffered JSON service authenticated with the daemon token. Ingress
/// enforces `body_limit` before calling the handler. The handler owns routes,
/// query and body decoding, and domain errors; this adapter renders failures.
/// Streaming and signed-body services use `extension.Service` directly.
pub fn json(
  body_limit: Int,
  handle: fn(extension.Daemon, List(String), request.Request(BitArray)) ->
    Result(response.Response(mist.ResponseData), http_api.Failure),
) -> extension.Service {
  extension.Service(
    admission: fn(_, _) {
      extension.Admission(extension.DaemonToken, body_limit)
    },
    handle: fn(daemon, path, req, _live) {
      let outcome = {
        use events <- result.try(http_api.wants_events(req))
        case events {
          True ->
            Error(http_api.Failure(
              406,
              "not_acceptable",
              "This service returns JSON",
            ))
          False -> handle(daemon, path, req)
        }
      }
      case outcome {
        Ok(reply) -> reply
        Error(failure) -> http_api.fail(failure)
      }
    },
  )
}
