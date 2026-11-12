import albedo/daemon/conversation
import albedo/daemon/images
import albedo/harness/extension
import albedo/harness/host
import albedo/harness/rpc
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result

pub fn extension() -> extension.Extension {
  extension.Extension(
    "files",
    "Read, search, and exactly edit workspace files and read uploaded images from Python.",
    ["python", "run"],
    [extension.ToolPlugin(instructions, [], ["files"], [#("files", image)])],
    extension.no_initialise,
  )
}

const instructions =
  "files.read(path, start_line=, end_line=, limit=) returns complete numbered lines; limit counts lines, and a separate max_chars= budget (default 16000 characters) stops very large windows and says where to resume, files.ls(path, pattern=) lists one directory, files.write(path, content) creates or replaces a whole file, and files.edit(path, old, new) replaces one exact unique string, reporting every occurrence with line ranges when it is not unique; retry it with line_hint=<line>. files.edit(path, [(old, new), ...]) applies several replacements to one file in order, all or none: the first that misses or is not unique names its number, and nothing is written; use it instead of reading, replacing and writing a file yourself. These return immediately, and awaiting them also works. await files.find(pattern, path, glob=, context=N, literal=, case_sensitive=, max_results=50, hidden=, ignored=) searches contents under one path or a list of them (a regex unless literal=True) with N surrounding lines. A missing root raises, hidden and ignored files are skipped unless hidden=True / ignored=True, and an empty result reports the searched root, file count, what was skipped, and skipped files that would match. await files.paths(pattern) searches names. Both run a background search and must be awaited; await parallel(...) runs several searches at once. Prefer these over rg, grep, find, ls, cat, and sed through run(). Uploaded images are also available as bytes: data = await files.image(index=0, entry=None) reads an image from this session. Indices start at zero. By default it uses the latest user message that contains images, even after later text-only messages; entry= selects a user transcript position. FilesError reports unavailable uploads; invalid Python arguments raise ValueError. Assign the bytes to a variable and open them with an image library (for example Image.open(io.BytesIO(data))) to crop or inspect the original upload. Do not search the daemon database or assume a local daemon path; this call also reaches the host from a remote kernel."

fn image(
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "files.image" -> {
      use #(position, index, before) <- result.try(
        rpc.args(
          args,
          {
            use position <- decode.optional_field(
              "entry",
              None,
              decode.optional(decode.int),
            )
            use index <- decode.optional_field("index", 0, decode.int)
            use before <- decode.optional_field("before", 0, decode.int)
            decode.success(#(position, index, before))
          },
          #("invalid", "entry, index and before must be integers"),
        ),
      )
      use _ <- result.try(case position, index, before {
        Some(position), _, _ if position < 1 ->
          Error(#("invalid", "entry must be a positive transcript position"))
        _, index, _ if index < 0 ->
          Error(#("invalid", "index must be nonnegative"))
        _, _, before if before < 0 ->
          Error(#("invalid", "before must be nonnegative"))
        _, _, _ -> Ok(Nil)
      })
      use lookup <- result.try(
        conversation.uploaded_image(
          context.store,
          context.session,
          position,
          index,
          before,
        )
        |> result.map_error(fn(message) { #("image_unavailable", message) }),
      )
      case lookup {
        conversation.ImageBefore(before) ->
          Ok(json.object([#("before", json.int(before))]))
        conversation.ImageFound(image) -> {
          use bytes <- result.try(
            images.bytes(context.store, image)
            |> result.replace_error(#(
              "image_unavailable",
              "uploaded image bytes not found",
            )),
          )
          Ok(
            json.object([
              #("data", json.string(bit_array.base64_encode(bytes, True))),
            ]),
          )
        }
      }
    }
    _ -> Error(#("unavailable", "unknown files operation"))
  }
}
