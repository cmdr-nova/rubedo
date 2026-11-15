//// Shared image generation tools. Providers supply only the authenticated
//// generation request; references, admission and publication stay shared.

import albedo/harness/extensions/imagegen/calls
import albedo/harness/sdk/capability
import albedo/harness/sdk/digest

import albedo/harness/sdk/extension
import albedo/harness/sdk/history as conversation
import albedo/harness/sdk/host
import albedo/harness/sdk/image
import albedo/harness/sdk/imagegen
import albedo/harness/sdk/images
import albedo/harness/sdk/rpc
import albedo/harness/sdk/storage
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

type Reference {
  Transcript(String)
  Inline(String, String)
}

type Generate {
  Generate(
    prompt: String,
    references: List(Reference),
    transparent: Bool,
    call_id: String,
    provider: Option(String),
  )
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "imagegen",
    "Image generation and reference editing through an enabled provider driver",
    ["python"],
    [
      extension.ToolPlugin(instructions, [], ["imagegen"], []),
      extension.StartupPlugin(start),
    ],
    extension.no_initialise,
    tables: [],
    reads:,
    uses:,
  )
}

/// The core tables imagegen's SQL reads: it pages a session's transcript
/// rows to find their images.
pub const reads = ["transcript"]

/// One admission serves the daemon's store. Each prepared composition leases
/// its session, so a call outlives a reload that keeps image generation, and
/// the routes of any composition reach it. The session's last lease ending
/// stops its calls.
fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  use started <- result.try(
    calls.start(storage.owner(host.storage))
    |> result.replace_error("image generation admission did not start"),
  )
  let calls.Started(admission:, stop:) = started
  use _ <- result.map(
    storage.stop_before_close(host.storage, stop)
    |> result.map_error(fn(reason) {
      stop()
      "image generation admission shutdown registration failed: " <> reason
    }),
  )
  [
    extension.StartedOwnedManaged(fn(preparation: extension.Preparation) {
      use lease <- result.map(
        calls.lease(admission, preparation.owner, preparation.session)
        |> result.replace_error(
          "image generation admission lease did not start",
        ),
      )
      let managed =
        extension.Managed(..extension.empty(), routes: [
          #("imagegen", fn(context, method, args) {
            handle(admission, context, method, args)
          }),
        ])
      Some(extension.owned(managed, lease.adopt, lease.close))
    }),
  ]
}

const instructions =
  "await imagegen.providers() lists the active image generation drivers (name, label). await imagegen.references(after=0, limit=50) lists this session's uploaded/tool images, returning images (reference, seq, index, mime_type, width, height), next_after and has_more. Pages scan at most limit transcript rows, not images; continue even when images is empty and has_more is true. await imagegen.generate(prompt, references=None, transparent_background=False, output=None, provider=None) generates one image using the named driver, or the sole active driver when omitted. Multiple drivers require an explicit provider; none is ever tried as a fallback. References are up to five local PNG/JPEG/WebP paths or explicit transcript:<seq>:<index> references from this session. Returns path, mime_type, width, height, bytes, request_id, generation_id. Files are saved without overwriting existing paths, by default under output/imagegen/generated-<uuid>.png. Outputs are PNG up to 5 MiB; local input files are at most 5 MiB combined. Transcript references support up to five images of at most 5 MiB each. ImagegenError reports host/provider errors; local validation and saving raise normal Python exceptions. Preview separately with show_image(result.path), subject to the active model's image edge limit. Generation may consume quota or incur provider charges. Never automatically retry an uncertain, interrupted or cancelled generation: it may have completed upstream. Codex uses the ChatGPT subscription and never falls back to a paid API."

fn handle(
  admission: calls.Admission(json.Json),
  context: host.Context,
  method: String,
  args: Dynamic,
) -> Result(json.Json, #(String, String)) {
  let answer = case method {
    "imagegen.providers" ->
      Ok(
        json.array(context.imagegens, fn(provider) {
          json.object([
            #("name", json.string(provider.name)),
            #("label", json.string(provider.label)),
          ])
        }),
      )
    "imagegen.references" -> {
      let decoder = {
        use after <- decode.optional_field("after", 0, decode.int)
        use limit <- decode.optional_field("limit", 50, decode.int)
        decode.success(#(after, limit))
      }
      use #(after, limit) <- result.try(rpc.args(
        args,
        decoder,
        "after and limit must be integers",
      ))
      use <- bool.guard(
        after < 0
          || after > 9_223_372_036_854_775_807
          || limit < 1
          || limit > 100,
        Error("after must be nonnegative and limit must be 1..100"),
      )
      references(context, after, limit)
    }
    "imagegen.begin" -> {
      use call_id <- result.try(rpc.args(
        args,
        decode.field("call_id", decode.string, decode.success),
        "call_id required",
      ))
      use _ <- result.try(calls.begin(admission, context.session, call_id))
      Ok(json.null())
    }
    "imagegen.cancel" -> {
      use call_id <- result.try(rpc.args(
        args,
        decode.field("call_id", decode.string, decode.success),
        "call_id required",
      ))
      calls.cancel(admission, context.session, call_id)
      Ok(json.null())
    }
    "imagegen.generate" -> {
      use request <- result.try(rpc.args(
        args,
        generate_decoder(),
        "invalid image generation arguments",
      ))
      use call <- result.try(calls.claim(
        admission,
        context.session,
        request.call_id,
      ))
      calls.run(call, fn() { generate(context, request) })
    }
    _ -> Error("unknown host operation")
  }
  answer |> result.map_error(fn(message) { #("imagegen", message) })
}

fn generate_decoder() -> decode.Decoder(Generate) {
  use prompt <- decode.field("prompt", decode.string)
  use references <- decode.optional_field(
    "references",
    [],
    decode.list(
      decode.one_of(decode.map(decode.string, Transcript), [
        {
          use mime <- decode.field("mime_type", decode.string)
          use data <- decode.field("data", decode.string)
          decode.success(Inline(mime, data))
        },
      ]),
    ),
  )
  use transparent <- decode.optional_field(
    "transparent_background",
    False,
    decode.bool,
  )
  use call_id <- decode.field("call_id", decode.string)
  use provider <- decode.optional_field(
    "provider",
    None,
    decode.optional(decode.string),
  )
  decode.success(Generate(prompt, references, transparent, call_id, provider))
}

/// Select only bounded row identities, then use the conversation's public decoder.
/// Capture the page's upper bound: no fit scan of the remaining session history.
fn rows(
  context: host.Context,
  after: Int,
  limit: Int,
) -> Result(List(transcript.SourcedEntry), String) {
  use seqs <- result.try(storage.read(
    context.storage,
    "SELECT seq FROM transcript WHERE session=? AND seq>? ORDER BY seq LIMIT ?",
    [sqlight.text(context.session), sqlight.int(after), sqlight.int(limit)],
    decode.field(0, decode.int, decode.success),
  ))
  case list.last(seqs) {
    Error(_) -> Ok([])
    Ok(upper) ->
      conversation.fold_sources(
        storage.ledger(context.storage),
        transcript.Snapshot(context.session, upper, 0),
        after + 1,
        upper,
        [],
        fn(acc, row) { transcript.Continue([row, ..acc]) },
      )
      |> result.map(list.reverse)
  }
}

fn row_images(row: transcript.SourcedEntry) -> List(types.Image) {
  case row.entry.input {
    types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
    _ -> []
  }
}

fn references(
  context: host.Context,
  after: Int,
  limit: Int,
) -> Result(json.Json, String) {
  use page <- result.try(rows(context, after, limit + 1))
  let selected = list.take(page, limit)
  let next =
    list.last(selected)
    |> result.map(fn(row) { row.source.seq })
    |> result.unwrap(after)
  Ok(
    json.object([
      #(
        "images",
        json.preprocessed_array(
          list.flat_map(selected, fn(row) {
            list.index_map(row_images(row), fn(image, index) {
              let #(mime, width, height, _) = types.image_meta(image)
              json.object([
                #("reference", json.string(reference(row.source.seq, index))),
                #("seq", json.int(row.source.seq)),
                #("index", json.int(index)),
                #("mime_type", json.string(mime)),
                #("width", json.int(width)),
                #("height", json.int(height)),
              ])
            })
          }),
        ),
      ),
      #("next_after", json.int(next)),
      #("has_more", json.bool(list.length(page) > limit)),
    ]),
  )
}

fn reference(seq: Int, index: Int) -> String {
  "transcript:" <> int.to_string(seq) <> ":" <> int.to_string(index)
}

fn resolve_reference(
  context: host.Context,
  ref: Reference,
) -> Result(imagegen.Image, String) {
  use #(mime, data) <- result.try(case ref {
    Inline(mime, data) -> Ok(#(mime, data))
    Transcript(ref) -> {
      use <- bool.guard(
        string.byte_size(ref) > 50,
        Error("invalid transcript reference"),
      )
      use #(seq, index) <- result.try(case string.split(ref, ":") {
        ["transcript", seq, index] -> {
          use seq <- result.try(
            int.parse(seq)
            |> result.replace_error("invalid transcript reference"),
          )
          use index <- result.try(
            int.parse(index)
            |> result.replace_error("invalid transcript reference"),
          )
          case
            seq > 0
            && seq <= 9_223_372_036_854_775_807
            && index >= 0
            && index <= 9_223_372_036_854_775_807
          {
            True -> Ok(#(seq, index))
            False -> Error("invalid transcript reference")
          }
        }
        _ ->
          Error(
            "references must be inline image data or explicit transcript references",
          )
      })
      use page <- result.try(rows(context, seq - 1, 1))
      use row <- result.try(
        list.first(page)
        |> result.replace_error("transcript image not found in this session"),
      )
      use <- bool.guard(
        row.source.seq != seq,
        Error("transcript image not found in this session"),
      )
      use selected <- result.try(
        list.drop(row_images(row), index)
        |> list.first
        |> result.replace_error("transcript image index not found"),
      )
      let #(mime, _, _, _) = types.image_meta(selected)
      use bytes <- result.try(
        images.bytes(storage.ledger(context.storage), selected)
        |> result.replace_error("transcript image payload unavailable"),
      )
      Ok(#(mime, digest.base64(bytes)))
    }
  })
  use validated <- result.try(image.from_base64(data))
  let #(actual, _, _, _) = types.image_meta(validated)
  use <- bool.guard(
    mime != actual,
    Error("reference MIME type does not match image bytes"),
  )
  Ok(imagegen.Image(mime, data))
}

fn generate(
  context: host.Context,
  request: Generate,
) -> Result(json.Json, String) {
  use provider <- result.try(selected(context.imagegens, request.provider))
  use <- bool.guard(
    string.trim(request.prompt) == ""
      || string.byte_size(request.prompt) > 32_768,
    Error("prompt must be nonempty and at most 32768 UTF-8 bytes"),
  )
  use <- bool.guard(
    list.length(request.references) > 5,
    Error("at most five references are allowed"),
  )
  use <- bool.guard(
    !calls.valid_id(request.call_id),
    Error(
      "call_id must contain only ASCII letters, digits, hyphen or underscore (1..128 bytes)",
    ),
  )
  let inline_bytes =
    list.fold(request.references, 0, fn(total, ref) {
      case ref {
        Inline(_, data) -> total + string.byte_size(data)
        Transcript(_) -> total
      }
    })
  use <- bool.guard(
    inline_bytes > 6_990_520,
    Error("local image references must be at most 5 MiB combined"),
  )
  use refs <- result.try(
    list.try_map(request.references, resolve_reference(context, _)),
  )
  use session <- result.try(conversation.get(
    storage.ledger(context.storage),
    context.session,
  ))
  use output <- result.try(
    provider.generate(imagegen.Request(
      request.prompt,
      refs,
      request.transparent,
      context.session,
      session.provider,
      request.call_id,
    )),
  )
  use <- bool.guard(
    string.byte_size(option.unwrap(output.request_id, "")) > 1024
      || string.byte_size(option.unwrap(output.generation_id, "")) > 1024,
    Error("image metadata exceeds limit; do not retry"),
  )
  use <- bool.guard(
    output.data == "" || string.byte_size(output.data) > 6_990_508,
    Error(
      "provider returned empty or oversized image; do not automatically retry",
    ),
  )
  Ok(
    json.object([
      #("data", json.string(output.data)),
      #("mime_type", json.string(output.mime_type)),
      #("request_id", json.nullable(output.request_id, json.string)),
      #("generation_id", json.nullable(output.generation_id, json.string)),
    ]),
  )
}

fn selected(
  providers: List(imagegen.Provider),
  name: Option(String),
) -> Result(imagegen.Provider, String) {
  use <- bool.guard(
    option.map(name, fn(name) {
      string.trim(name) == "" || string.byte_size(name) > 128
    })
      |> option.unwrap(False),
    Error("provider must be nonempty text of at most 128 UTF-8 bytes"),
  )
  let candidates = case name {
    None -> providers
    Some(name) -> list.filter(providers, fn(provider) { provider.name == name })
  }
  case candidates {
    [provider] -> Ok(provider)
    [] ->
      Error(
        "no matching image generation provider is active; enable its extension and reload",
      )
    _ ->
      Error(
        "multiple image generation providers match; specify provider explicitly",
      )
  }
}

/// The host capabilities this extension uses: it calls the session's image
/// generation providers.
pub const uses = [capability.Providers]
