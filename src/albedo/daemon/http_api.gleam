//// Protocol 3 HTTP admission and wire values. Domain owners decide effects;
//// this module validates client syntax for session creation, input, ACP
//// attachment, and paging. The shared failure, reply, and request decoding
//// contract lives in `albedo/harness/sdk/http_api`.

import albedo/clock
import albedo/daemon/acp
import albedo/daemon/operations
import albedo/daemon/session/creation
import albedo/daemon/uploads
import albedo/harness/context_limits
import albedo/harness/location
import albedo/harness/sdk/editor_mcp
import albedo/harness/sdk/http_api as sdk_http_api
import albedo/text_scalars
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

pub const ordinary_body_limit = 65_536

/// Room for message text, ten 5 MiB images and 20 MiB of files, base64 encoded.
pub const input_body_limit = 100_200_000

/// The most images one message may attach.
pub const max_message_images = 10

/// The most pasted texts one message may carry.
pub const max_message_pastes = 20

pub type ImageUpload {
  ImageUpload(mime_type: String, data: String)
}

pub type Input {
  MessageInput(
    text: String,
    images: List(ImageUpload),
    pastes: List(String),
    files: List(uploads.Upload),
    client_id: Option(String),
  )
  ContinueInput(client_id: Option(String))
  SkillInput(
    candidate_id: String,
    catalog_revision: String,
    arguments: String,
    client_id: Option(String),
  )
  CommandInput(
    command_id: String,
    arguments: Dynamic,
    client_id: Option(String),
  )
  AcpPromptInput(blocks: List(acp.Block))
}

pub type AcpAttach {
  AcpAttach(workspace: String, servers: List(editor_mcp.McpServer))
}

pub type Interrupt {
  Interrupt(run_id: Option(String), through_input_order: Int)
}

/// 16 random bytes as lowercase hex. The listener captures this identity
/// once at daemon startup.
pub fn instance_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode
  |> string.lowercase
}

/// Catalog entries have an individual limit as well as the page budget.
pub fn bounded_catalog(
  values: List(json.Json),
  budget: Int,
) -> Result(List(json.Json), sdk_http_api.Failure) {
  sdk_http_api.bounded_prefix(
    values,
    budget,
    fn(value) {
      let bytes = sdk_http_api.encoded_size(value)
      case bytes > 65_536 {
        True ->
          Error(sdk_http_api.Failure(
            503,
            "catalog_item_unavailable",
            "catalog item exceeds its encoded size limit",
          ))
        False -> Ok(#(value, bytes + 1))
      }
    },
    [],
  )
  |> result.map(fn(items) { list.map(items, fn(item) { item.1 }) })
}

/// A chunked request body of at most `limit` bytes. Mist 6's whole-body
/// chunked reader does not enforce its byte limit, so this decodes the framing
/// itself and refuses an oversized chunk before reading its payload. The whole
/// body must arrive within 15 seconds.
pub fn read_chunked(
  connection: mist.Connection,
  limit: Int,
) -> Result(BitArray, mist.ReadError) {
  case chunked_source(connection) {
    Error(Nil) -> Error(mist.MalformedBody)
    Ok(#(buffered, receive)) -> {
      let source = Source(receive, clock.monotonic_ms() + 15_000)
      case chunks(source, buffered, limit, []) {
        Ok(#(body, <<>>)) -> Ok(body)
        Ok(_) | Error(Malformed) -> Error(mist.MalformedBody)
        Error(TooLarge) -> Error(mist.ExcessBody)
      }
    }
  }
}

type ChunkError {
  TooLarge
  Malformed
}

/// Reads more of the request from its socket until the body's deadline.
type Source {
  Source(receive: fn(Int, Int) -> Result(BitArray, Dynamic), deadline: Int)
}

/// The body's chunks, then whatever followed its trailers.
fn chunks(
  source: Source,
  buffered: BitArray,
  remaining: Int,
  pieces: List(BitArray),
) -> Result(#(BitArray, BitArray), ChunkError) {
  use #(line, rest) <- result.try(line(source, buffered, 8192))
  let digits = case bit_array_split_once(line, <<";">>) {
    Ok(#(digits, _)) -> digits
    Error(Nil) -> line
  }
  use size <- result.try(chunk_size(digits))
  case size {
    0 -> {
      use trailing <- result.map(trailers(source, rest, 8192))
      #(bit_array.concat(list.reverse(pieces)), trailing)
    }
    _ if size > remaining -> Error(TooLarge)
    _ -> {
      use #(payload, rest) <- result.try(exact(source, rest, size))
      use #(ending, rest) <- result.try(exact(source, rest, 2))
      case ending {
        <<13, 10>> ->
          chunks(source, rest, remaining - size, [payload, ..pieces])
        _ -> Error(Malformed)
      }
    }
  }
}

/// One to sixteen hex digits.
fn chunk_size(digits: BitArray) -> Result(Int, ChunkError) {
  let size = bit_array.byte_size(digits)
  use text <- result.try(
    bit_array.to_string(digits) |> result.replace_error(Malformed),
  )
  case size > 0 && size <= 16 && all_bytes(digits, is_hex_digit) {
    True -> int.base_parse(text, 16) |> result.replace_error(Malformed)
    False -> Error(Malformed)
  }
}

/// Trailer fields up to the blank line that ends them. A trailer may not set a
/// field that frames or authorizes the request.
fn trailers(
  source: Source,
  buffered: BitArray,
  remaining: Int,
) -> Result(BitArray, ChunkError) {
  use #(line, rest) <- result.try(line(source, buffered, remaining))
  case line {
    <<>> -> Ok(rest)
    _ -> {
      use #(name, _) <- result.try(
        bit_array_split_once(line, <<":">>) |> result.replace_error(Malformed),
      )
      use name <- result.try(
        bit_array.to_string(name) |> result.replace_error(Malformed),
      )
      let forbidden = [
        "authorization", "content-length", "transfer-encoding", "content-type",
        "origin", "host",
      ]
      case is_token(name) && !list.contains(forbidden, string.lowercase(name)) {
        True ->
          trailers(source, rest, remaining - bit_array.byte_size(line) - 2)
        False -> Error(Malformed)
      }
    }
  }
}

/// A field name's token characters. Like the regular expression this
/// replaced, a single final newline is allowed.
fn is_token(name: String) -> Bool {
  let name = case string.ends_with(name, "\n") {
    True -> text_scalars.take(name, text_scalars.length(name) - 1)
    False -> name
  }
  name != "" && all_bytes(<<name:utf8>>, is_token_byte)
}

fn is_token_byte(byte: Int) -> Bool {
  is_alphanumeric(byte)
  || list.contains(
    [
      0x21,
      0x23,
      0x24,
      0x25,
      0x26,
      0x27,
      0x2A,
      0x2B,
      0x2E,
      0x5E,
      0x5F,
      0x60,
      0x7C,
      0x7E,
      0x2D,
    ],
    byte,
  )
}

fn is_alphanumeric(byte: Int) -> Bool {
  { byte >= 0x30 && byte <= 0x39 }
  || { byte >= 0x41 && byte <= 0x5A }
  || { byte >= 0x61 && byte <= 0x7A }
}

fn is_hex_digit(byte: Int) -> Bool {
  { byte >= 0x30 && byte <= 0x39 }
  || { byte >= 0x41 && byte <= 0x46 }
  || { byte >= 0x61 && byte <= 0x66 }
}

fn all_bytes(bytes: BitArray, accept: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> accept(byte) && all_bytes(rest, accept)
    _ -> True
  }
}

/// A line ending in CRLF that starts within `limit` bytes.
fn line(
  source: Source,
  buffered: BitArray,
  limit: Int,
) -> Result(#(BitArray, BitArray), ChunkError) {
  use <- bool.guard(limit <= 0, Error(Malformed))
  case bit_array_split_once(buffered, <<13, 10>>) {
    Ok(#(line, rest)) ->
      case bit_array.byte_size(line) <= limit {
        True -> Ok(#(line, rest))
        False -> Error(Malformed)
      }
    Error(Nil) ->
      case bit_array.byte_size(buffered) < limit {
        True -> {
          use more <- result.try(receive(source, 1))
          line(source, bit_array.append(buffered, more), limit)
        }
        False -> Error(Malformed)
      }
  }
}

/// Exactly `size` bytes.
fn exact(
  source: Source,
  buffered: BitArray,
  size: Int,
) -> Result(#(BitArray, BitArray), ChunkError) {
  case buffered {
    <<value:bytes-size(size), rest:bytes>> -> Ok(#(value, rest))
    _ -> {
      use more <- result.try(receive(
        source,
        size - bit_array.byte_size(buffered),
      ))
      exact(source, bit_array.append(buffered, more), size)
    }
  }
}

fn receive(source: Source, amount: Int) -> Result(BitArray, ChunkError) {
  let timeout = source.deadline - clock.monotonic_ms()
  use <- bool.guard(timeout <= 0, Error(Malformed))
  case source.receive(amount, timeout) {
    Ok(bytes) if bytes != <<>> -> Ok(bytes)
    _ -> Error(Malformed)
  }
}

/// The parts of `bytes` before and after the first `separator`.
fn bit_array_split_once(
  bytes: BitArray,
  separator: BitArray,
) -> Result(#(BitArray, BitArray), Nil) {
  case binary_match(bytes, separator) {
    Ok(#(at, length)) -> {
      let assert <<before:bytes-size(at), _:bytes-size(length), after:bytes>> =
        bytes
      Ok(#(before, after))
    }
    Error(Nil) -> Error(Nil)
  }
}

/// `binary:match`: the position and length of the first match.
fn binary_match(
  bytes: BitArray,
  pattern: BitArray,
) -> Result(#(Int, Int), Nil) {
  let found = erlang_binary_match(bytes, pattern)
  case decode.run(found, decode.at([0], decode.int)) {
    Ok(at) -> Ok(#(at, bit_array.byte_size(pattern)))
    Error(_) -> Error(Nil)
  }
}

@external(erlang, "binary", "match")
fn erlang_binary_match(bytes: BitArray, pattern: BitArray) -> Dynamic

/// The bytes mist buffered past the request head and a reader for more, for
/// a request whose body mist has not started reading.
@external(erlang, "albedo_http_api", "chunked_source")
fn chunked_source(
  connection: mist.Connection,
) -> Result(#(BitArray, fn(Int, Int) -> Result(BitArray, Dynamic)), Nil)

/// A session's compaction window: a positive token count.
pub fn context_window() -> decode.Decoder(Int) {
  use tokens <- decode.then(decode.int)
  case context_limits.is_window(tokens) {
    True -> decode.success(tokens)
    False -> decode.failure(0, "a positive token count")
  }
}

fn nullable_string(
  key: String,
  next: fn(Option(String)) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  let #(maximum, nonempty) = case key {
    "name" -> #(4096, False)
    "effort" -> #(100, False)
    "client_id" -> #(512, False)
    _ -> #(512, True)
  }
  let value = case key {
    "client_id" ->
      decode.map(sdk_http_api.bounded_string(maximum, nonempty), option.Some)
    _ -> decode.optional(sdk_http_api.bounded_string(maximum, nonempty))
  }
  decode.optional_field(key, None, value, next)
}

pub fn creation(
  req: request.Request(BitArray),
) -> Result(creation.Intent, sdk_http_api.Failure) {
  use kind <- result.try(sdk_http_api.body(
    req,
    [
      "kind", "workspace", "name", "provider_profile", "model", "effort",
      "context_window", "cyber_access", "source_session_id", "checkpoint_id",
      "side_question_id", "parent_id", "address", "initial_input_id", "task",
      "client_id", "mcp_servers",
    ],
    decode.field("kind", decode.string, decode.success),
  ))
  case kind {
    "acp" ->
      sdk_http_api.body(req, ["kind", "workspace", "mcp_servers"], {
        use workspace <- decode.field(
          "workspace",
          sdk_http_api.bounded_string(4096, True),
        )
        use servers <- decode.field("mcp_servers", mcp_servers())
        decode.success(creation.AcpSession(workspace, servers, []))
      })
    "new" ->
      sdk_http_api.body(
        req,
        [
          "kind", "workspace", "name", "provider_profile", "model", "effort",
          "context_window", "cyber_access",
        ],
        {
          use workspace <- decode.field(
            "workspace",
            sdk_http_api.bounded_string(4096, True),
          )
          use name <- nullable_string("name")
          use provider <- nullable_string("provider_profile")
          use model <- nullable_string("model")
          use effort <- nullable_string("effort")
          use window <- decode.optional_field(
            "context_window",
            None,
            decode.optional(context_window()),
          )
          use cyber_access <- decode.optional_field(
            "cyber_access",
            None,
            decode.optional(
              decode.string
              |> decode.then(fn(value) {
                case value {
                  "daybreak_blue" -> decode.success(value)
                  _ ->
                    decode.failure(
                      value,
                      "cyber_access must be daybreak_blue or null",
                    )
                }
              }),
            ),
          )
          decode.success(creation.NewSession(
            workspace,
            name,
            provider,
            model,
            effort,
            window,
            cyber_access,
          ))
        },
      )
    "side_question" ->
      sdk_http_api.body(
        req,
        ["kind", "source_session_id", "side_question_id", "name"],
        {
          use source <- decode.field(
            "source_session_id",
            sdk_http_api.bounded_string(512, True),
          )
          use question <- decode.field(
            "side_question_id",
            sdk_http_api.bounded_string(512, True),
          )
          use name <- nullable_string("name")
          decode.success(creation.SideQuestionSession(
            source,
            question,
            name,
            None,
          ))
        },
      )
    "fork" ->
      sdk_http_api.body(
        req,
        ["kind", "source_session_id", "checkpoint_id", "name"],
        {
          use source <- decode.field(
            "source_session_id",
            sdk_http_api.bounded_string(512, True),
          )
          use checkpoint <- decode.field(
            "checkpoint_id",
            sdk_http_api.bounded_string(512, True),
          )
          use name <- nullable_string("name")
          decode.success(creation.ForkSession(source, checkpoint, name))
        },
      )
    "child" ->
      sdk_http_api.body(
        req,
        [
          "kind",
          "parent_id",
          "address",
          "name",
          "initial_input_id",
          "task",
          "model",
          "effort",
        ],
        {
          use parent <- decode.field(
            "parent_id",
            sdk_http_api.bounded_string(512, True),
          )
          use address <- decode.field(
            "address",
            sdk_http_api.bounded_string(512, True),
          )
          use name <- decode.field(
            "name",
            sdk_http_api.bounded_string(4096, False),
          )
          use input_id <- decode.field(
            "initial_input_id",
            sdk_http_api.bounded_string(512, True),
          )
          use task <- decode.field("task", decode.string)
          use model <- nullable_string("model")
          use effort <- nullable_string("effort")
          decode.success(creation.ChildSession(
            parent,
            address,
            name,
            input_id,
            task,
            model,
            effort,
          ))
        },
      )
    _ -> Error(sdk_http_api.invalid("unknown session creation kind"))
  }
}

pub fn acp_attach(
  req: request.Request(BitArray),
) -> Result(AcpAttach, sdk_http_api.Failure) {
  sdk_http_api.body(req, ["workspace", "mcp_servers"], {
    use workspace <- decode.field(
      "workspace",
      sdk_http_api.bounded_string(4096, True),
    )
    use servers <- decode.field("mcp_servers", mcp_servers())
    decode.success(AcpAttach(workspace, servers))
  })
}

/// The ACP attachment token header, as the digest the daemon keeps.
pub fn attachment_token(
  req: request.Request(a),
) -> Result(Option(acp.Digest), sdk_http_api.Failure) {
  case request.get_header(req, "albedo-attachment-token") {
    Error(_) -> Ok(None)
    Ok(token) ->
      acp.digest(token)
      |> result.map(Some)
      |> result.replace_error(sdk_http_api.invalid(
        "attachment token is malformed",
      ))
  }
}

pub fn require_attachment_token(
  req: request.Request(a),
) -> Result(acp.Digest, sdk_http_api.Failure) {
  use token <- result.try(attachment_token(req))
  option.to_result(
    token,
    sdk_http_api.Failure(
      400,
      "attachment_token_required",
      "an attachment token is required",
    ),
  )
}

fn mcp_servers() -> decode.Decoder(List(editor_mcp.McpServer)) {
  use servers <- decode.then(
    decode.list(
      sdk_http_api.object(["name", "command", "args", "env"], {
        use name <- decode.field("name", mcp_name())
        use command <- decode.field(
          "command",
          sdk_http_api.bounded_string(4096, True),
        )
        use args <- decode.field(
          "args",
          decode.list(sdk_http_api.bounded_string(32_768, False)),
        )
        use env <- decode.field(
          "env",
          decode.list(
            sdk_http_api.object(["name", "value"], {
              use name <- decode.field("name", env_name())
              use value <- decode.field(
                "value",
                sdk_http_api.bounded_string(32_768, False),
              )
              decode.success(editor_mcp.EnvVariable(name, value))
            }),
          ),
        )
        decode.success(editor_mcp.McpServer(name, command, args, env))
      }),
    ),
  )
  case
    list.length(servers) <= 32
    && list.all(servers, fn(server) {
      list.length(server.args) <= 256 && list.length(server.env) <= 128
    })
  {
    True -> decode.success(servers)
    False -> decode.failure(servers, "bounded MCP servers")
  }
}

fn mcp_name() -> decode.Decoder(String) {
  use name <- decode.then(decode.string)
  let length = string.byte_size(name)
  case
    length >= 1
    && length <= 64
    && string.to_graphemes(name)
    |> list.all(fn(char) {
      string.contains(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
        char,
      )
    })
  {
    True -> decode.success(name)
    False -> decode.failure(name, "MCP server name")
  }
}

fn env_name() -> decode.Decoder(String) {
  use name <- decode.then(decode.string)
  let chars = string.to_graphemes(name)
  let word = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
  case chars {
    [first, ..rest] ->
      case
        string.contains(word, first)
        && list.length(chars) <= 128
        && list.all(rest, fn(char) {
          string.contains(word <> "0123456789", char)
        })
      {
        True -> decode.success(name)
        False -> decode.failure(name, "environment variable name")
      }
    [] -> decode.failure(name, "environment variable name")
  }
}

fn acp_blocks() -> decode.Decoder(List(acp.Block)) {
  let optional_text = fn(key, maximum, next) {
    decode.optional_field(
      key,
      None,
      decode.optional(sdk_http_api.bounded_string(maximum, False)),
      next,
    )
  }
  let optional_dynamic = fn(key, next) {
    decode.optional_field(key, None, decode.map(decode.dynamic, Some), next)
  }
  use blocks <- decode.then(
    decode.list({
      use kind <- decode.field("type", decode.string)
      case kind {
        "text" ->
          sdk_http_api.object(["type", "text", "annotations", "meta"], {
            use text <- decode.field(
              "text",
              sdk_http_api.bounded_string(1_048_576, False),
            )
            use annotations <- optional_dynamic("annotations")
            use meta <- optional_dynamic("meta")
            decode.success(acp.TextBlock(text, annotations, meta))
          })
        "resource_link" ->
          sdk_http_api.object(
            [
              "type", "uri", "name", "title", "description", "mime_type", "size",
              "annotations", "meta",
            ],
            {
              use uri <- decode.field(
                "uri",
                sdk_http_api.bounded_string(8192, True),
              )
              use name <- decode.field(
                "name",
                sdk_http_api.bounded_string(4096, False),
              )
              use title <- optional_text("title", 4096)
              use description <- optional_text("description", 16_384)
              use mime_type <- optional_text("mime_type", 256)
              use size <- decode.optional_field(
                "size",
                None,
                decode.optional({
                  use size <- decode.then(decode.int)
                  case size >= 0 {
                    True -> decode.success(size)
                    False -> decode.failure(0, "nonnegative resource size")
                  }
                }),
              )
              let path_decoder =
                decode.then(decode.success(acp.file_path(uri)), fn(path) {
                  case path {
                    Ok(path) -> decode.success(path)
                    Error(_) -> decode.failure(None, "valid resource URI")
                  }
                })
              use path <- decode.then(path_decoder)
              use annotations <- optional_dynamic("annotations")
              use meta <- optional_dynamic("meta")
              decode.success(acp.ResourceLink(
                uri,
                name,
                title,
                description,
                mime_type,
                size,
                path,
                annotations,
                meta,
              ))
            },
          )
        _ -> decode.failure(acp.TextBlock("", None, None), "ACP prompt block")
      }
    }),
  )
  case blocks != [] && list.length(blocks) <= 256 {
    True -> decode.success(blocks)
    False -> decode.failure(blocks, "one to 256 ACP prompt blocks")
  }
}

pub fn input(
  req: request.Request(BitArray),
) -> Result(Input, sdk_http_api.Failure) {
  use kind <- result.try(sdk_http_api.body(
    req,
    [
      "kind", "text", "images", "pastes", "files", "client_id", "candidate_id",
      "catalog_revision", "arguments", "command_id", "blocks",
    ],
    decode.field("kind", decode.string, decode.success),
  ))
  case kind {
    "acp_prompt" ->
      sdk_http_api.body(req, ["kind", "blocks"], {
        use blocks <- decode.field("blocks", acp_blocks())
        decode.success(AcpPromptInput(blocks))
      })
    "message" ->
      sdk_http_api.body(
        req,
        ["kind", "text", "images", "pastes", "files", "client_id"],
        {
          use text <- decode.field("text", decode.string)
          use images <- decode.optional_field(
            "images",
            [],
            decode.list(
              sdk_http_api.object(["mime_type", "data"], {
                use mime_type <- decode.field(
                  "mime_type",
                  sdk_http_api.bounded_string(256, True),
                )
                use data <- decode.field("data", decode.string)
                decode.success(ImageUpload(mime_type, data))
              }),
            ),
          )
          use pastes <- decode.optional_field(
            "pastes",
            [],
            decode.list(decode.string),
          )
          use client_id <- nullable_string("client_id")
          use files <- decode.optional_field(
            "files",
            [],
            decode.list(
              sdk_http_api.object(["name", "data"], {
                use name <- decode.field(
                  "name",
                  sdk_http_api.bounded_string(255, True),
                )
                use data <- decode.field("data", decode.string)
                decode.success(uploads.Upload(name, data))
              }),
            ),
          )
          decode.success(MessageInput(text, images, pastes, files, client_id))
        },
      )
      |> result.try(fn(input) {
        case input {
          MessageInput(images:, pastes:, files:, ..) ->
            case
              list.length(images) > max_message_images,
              list.length(pastes) > max_message_pastes,
              list.length(files) > uploads.max_files
            {
              True, _, _ -> Error(at_most(max_message_images, "images"))
              _, True, _ -> Error(at_most(max_message_pastes, "pastes"))
              _, _, True -> Error(at_most(uploads.max_files, "files"))
              False, False, False -> Ok(input)
            }
          _ -> Ok(input)
        }
      })
    "continue" ->
      sdk_http_api.body(req, ["kind", "client_id"], {
        use client_id <- nullable_string("client_id")
        decode.success(ContinueInput(client_id))
      })
    "skill" ->
      sdk_http_api.body(
        req,
        ["kind", "candidate_id", "catalog_revision", "arguments", "client_id"],
        {
          use candidate <- decode.field(
            "candidate_id",
            sdk_http_api.bounded_string(512, True),
          )
          use revision <- decode.field(
            "catalog_revision",
            sdk_http_api.bounded_string(512, True),
          )
          use arguments <- decode.field("arguments", decode.string)
          use client_id <- nullable_string("client_id")
          decode.success(SkillInput(candidate, revision, arguments, client_id))
        },
      )
    "command" ->
      sdk_http_api.body(req, ["kind", "command_id", "arguments", "client_id"], {
        use command_id <- decode.field(
          "command_id",
          sdk_http_api.bounded_string(512, True),
        )
        use arguments <- decode.field("arguments", decode.dynamic)
        use client_id <- nullable_string("client_id")
        decode.success(CommandInput(command_id, arguments, client_id))
      })
    _ -> Error(sdk_http_api.invalid("unknown input kind"))
  }
}

fn at_most(limit: Int, what: String) -> sdk_http_api.Failure {
  sdk_http_api.invalid(
    "a message carries at most " <> int.to_string(limit) <> " " <> what,
  )
}

pub fn interrupt(
  req: request.Request(BitArray),
) -> Result(Interrupt, sdk_http_api.Failure) {
  sdk_http_api.body(req, ["run_id", "through_input_order"], {
    use run_id <- decode.field(
      "run_id",
      decode.optional(sdk_http_api.bounded_string(512, True)),
    )
    use through <- decode.field("through_input_order", decode.int)
    decode.success(Interrupt(run_id, through))
  })
  |> result.try(fn(interrupt) {
    case
      interrupt.through_input_order >= 0
      && interrupt.through_input_order <= 9_007_199_254_740_991
    {
      True -> Ok(interrupt)
      False ->
        Error(sdk_http_api.invalid("input order is outside its allowed range"))
    }
  })
}

pub fn input_intent(input: Input) -> json.Json {
  case input {
    MessageInput(text, images, pastes, files, _) -> {
      let message =
        operations.message_intent(
          text,
          pastes,
          list.map(images, fn(image) { #(image.mime_type, image.data) }),
        )
      case files {
        [] -> message
        _ ->
          json.object([
            #("message", message),
            #(
              "files",
              json.array(files, fn(file) {
                json.object([
                  #("name", json.string(file.name)),
                  #("data", json.string(file.data)),
                ])
              }),
            ),
          ])
      }
    }
    ContinueInput(_) -> json.object([#("kind", json.string("continue"))])
    SkillInput(candidate, revision, arguments, _) ->
      json.object([
        #("kind", json.string("skill")),
        #("candidate_id", json.string(candidate)),
        #("catalog_revision", json.string(revision)),
        #("arguments", json.string(arguments)),
      ])
    CommandInput(command, arguments, _) ->
      json.object([
        #("kind", json.string("command")),
        #("command_id", json.string(command)),
        #("arguments", sdk_http_api.dynamic_json(arguments)),
      ])
    AcpPromptInput(blocks) ->
      json.object([
        #("kind", json.string("acp_prompt")),
        #("blocks", acp.encode_blocks(blocks, sdk_http_api.dynamic_json)),
      ])
  }
}

pub fn failure(code: String) -> sdk_http_api.Failure {
  case code {
    "title_generation_in_progress" ->
      sdk_http_api.Failure(409, code, "title generation is already running")
    "active_output_unavailable" ->
      sdk_http_api.Failure(503, code, "unfinished output is unavailable")
    "overlay_reattach_required" ->
      sdk_http_api.Failure(
        409,
        code,
        "the editor MCP overlay was lost after a restart; resume from the editor to resupply it",
      )
    "overlay_installed_reload_failed" ->
      sdk_http_api.Failure(
        409,
        code,
        "the installed editor MCP overlay requires a reload; resume from the editor to retry",
      )
    "attachment_lost" ->
      sdk_http_api.Failure(
        409,
        code,
        "this connection no longer holds the session's attachment",
      )
    "creation_conflict" ->
      sdk_http_api.Failure(
        409,
        code,
        "an ACP session with this identity has another intent",
      )
    "image_invalid" ->
      sdk_http_api.Failure(400, code, "image payload is invalid")
    "attached file is not valid base64"
    | "attached file must have a plain filename" ->
      sdk_http_api.Failure(400, "attachment_invalid", code)
    "attached files exceed 20 MiB" ->
      sdk_http_api.Failure(413, "attachments_too_large", code)
    "file attachments require a local workspace" ->
      sdk_http_api.Failure(400, "attachment_workspace_unsupported", code)
    "message is empty" -> sdk_http_api.Failure(400, "message_empty", code)
    "input_not_waiting" ->
      sdk_http_api.Failure(
        409,
        code,
        "the session already read this input, or it was cancelled",
      )
    "input_not_editable" ->
      sdk_http_api.Failure(
        409,
        code,
        "only a person's typed message can be held or edited",
      )
    "configuration_changed" | "family_changed" ->
      sdk_http_api.Failure(
        412,
        code,
        "observed configuration or family changed",
      )
    "daemon is shutting down" ->
      sdk_http_api.Failure(503, "daemon_unavailable", "daemon is unavailable")
    "admission_interrupted" ->
      sdk_http_api.Failure(
        503,
        "daemon_unavailable",
        "the session stopped before its input was admitted; retry the same input id",
      )
    "session_has_children" ->
      sdk_http_api.Failure(
        409,
        code,
        "leaf deletion requires a session without children",
      )
    "context_changed" ->
      sdk_http_api.Failure(
        410,
        code,
        "prepared context changed; read a new snapshot",
      )
    "catalog_changed" ->
      sdk_http_api.Failure(409, code, "discovery changed; refresh the catalog")
    "history changed while the summary was written" ->
      sdk_http_api.Failure(409, "history_changed", code)
    "settings_changed" ->
      sdk_http_api.Failure(
        412,
        code,
        "provider settings changed during the edit",
      )
    "session_busy"
    | "session must be idle to upgrade the kernel"
    | "session must be idle to change workspace"
    | "session must be idle to compact"
    | "session must be idle to delete"
    | "session must be idle to rewind"
    | "kernel preparation is already in progress" ->
      sdk_http_api.Failure(409, "session_busy", code)
    "pin_move_unpinned" ->
      sdk_http_api.Failure(
        400,
        code,
        "only a pinned session can be moved among the pins",
      )
    "pin_target_invalid" ->
      sdk_http_api.Failure(
        409,
        code,
        "the session to move before is not pinned",
      )
    "candidate_unavailable" ->
      sdk_http_api.Failure(409, code, "selected capability is unavailable")
    "duplicate candidate preference" ->
      sdk_http_api.Failure(400, "candidate_conflict", code)
    "selection_conflict" ->
      sdk_http_api.Failure(
        400,
        code,
        "choose one compaction strategy in a selection patch",
      )
    "selection_invalid" ->
      sdk_http_api.Failure(
        400,
        code,
        "selected extensions have incompatible capabilities or unmet dependencies",
      )
    "unsupported reasoning effort" ->
      sdk_http_api.Failure(400, "effort_invalid", code)
    "fast mode unavailable: " <> _ ->
      sdk_http_api.Failure(400, "fast_unsupported", code)
    "cannot verify fast mode: " <> _ ->
      sdk_http_api.Failure(400, "fast_unknown", code)
    "no compaction strategy is enabled"
    | "no conversation history to compact" ->
      sdk_http_api.Failure(409, "compaction_unavailable", code)
    "queue_full" ->
      sdk_http_api.Failure(429, code, "the session's inbox is full")
    _ -> {
      let rejection = creation.failure(code)
      sdk_http_api.Failure(rejection.status, rejection.code, rejection.detail)
    }
  }
}

pub fn answer(
  outcome: Result(response.Response(mist.ResponseData), sdk_http_api.Failure),
) -> response.Response(mist.ResponseData) {
  case outcome {
    Ok(response) -> response
    Error(failure) -> sdk_http_api.fail(failure)
  }
}

pub fn json_parameters(
  req: request.Request(a),
  allowed: List(String),
) -> Result(List(#(String, String)), sdk_http_api.Failure) {
  use _ <- result.try(sdk_http_api.accepts_json(req))
  sdk_http_api.parameters(req, allowed)
}

pub fn limit_parameter(
  parameters: List(#(String, String)),
  default: Int,
) -> Result(Int, sdk_http_api.Failure) {
  use limit <- result.try(sdk_http_api.integer_parameter(
    parameters,
    "limit",
    default,
    200,
  ))
  case limit > 0 {
    True -> Ok(limit)
    False -> Error(sdk_http_api.invalid("limit must be between 1 and 200"))
  }
}

pub fn workspace_failure(failure: location.Failure) -> sdk_http_api.Failure {
  let rejection = creation.workspace_failure(failure)
  sdk_http_api.Failure(rejection.status, rejection.code, rejection.detail)
}

pub fn page_binding(
  req: request.Request(a),
  parameters: List(#(String, String)),
) -> String {
  req.path
  <> "?"
  <> uri.query_to_string(
    list.filter(parameters, fn(pair) { pair.0 != "next" })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) }),
  )
}

pub fn page_cursor(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
) -> Result(Option(String), sdk_http_api.Failure) {
  case list.key_find(parameters, "next") {
    Error(_) -> Ok(None)
    Ok(token) ->
      sdk_http_api.page_state(
        secret,
        page_binding(req, parameters) <> binding,
        token,
      )
      |> result.map(Some)
      |> result.map_error(fn(code) {
        case code {
          "continuation_expired" ->
            sdk_http_api.Failure(410, code, "continuation expired")
          _ ->
            sdk_http_api.invalid(
              "continuation does not belong to this resource and query",
            )
        }
      })
  }
}

pub fn page_offset(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
  initial: Int,
) -> Result(Int, sdk_http_api.Failure) {
  use cursor <- result.try(page_cursor(secret, req, parameters, binding))
  case cursor {
    None -> Ok(initial)
    Some(state) ->
      int.parse(state)
      |> result.map_error(fn(_) { sdk_http_api.invalid("invalid continuation") })
  }
}

pub fn continuation(
  secret: String,
  req: request.Request(a),
  parameters: List(#(String, String)),
  binding: String,
  state: Int,
) -> json.Json {
  json.string(sdk_http_api.page_token(
    secret,
    page_binding(req, parameters) <> binding,
    int.to_string(state),
  ))
}

pub fn boolean_parameter(
  parameters: List(#(String, String)),
  name: String,
) -> Result(Option(Bool), sdk_http_api.Failure) {
  case list.key_find(parameters, name) {
    Error(_) -> Ok(None)
    Ok("true") -> Ok(Some(True))
    Ok("false") -> Ok(Some(False))
    Ok(_) -> Error(sdk_http_api.invalid(name <> " must be true or false"))
  }
}

/// Translate native admission failures without changing their HTTP meaning.
pub fn native_failure(value: #(Int, String, String)) -> sdk_http_api.Failure {
  sdk_http_api.Failure(value.0, value.1, value.2)
}
