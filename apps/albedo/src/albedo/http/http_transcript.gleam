//// Bounded transcript pages and content reads over durable session history.

import albedo_sdk/storage
import albedo_sdk/transcript

import albedo/history/conversation
import albedo/history/projection as history_projection
import albedo/http/http_api
import albedo/refusal.{type Refusal}
import albedo/session/session_lookup
import albedo/storage/images as stored_images
import albedo_bytes/scalars
import albedo_model as types
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/images
import albedo_sdk/renderer
import albedo_sdk/store
import albedo_web/byte_range
import albedo_web/etag
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub type Cursor {
  Cursor(
    upper: Int,
    continuation_upper: Int,
    direction: String,
    position: Int,
    continuation_after: Int,
    entry_offset: Int,
    only_continuations: Bool,
    rows: Int,
    /// On a backwards page, how many of the newest entries this read finds a
    /// newer page already showed: a row with more entries than a page holds
    /// is shown over several pages, newest entries first.
    hidden: Int,
  )
}

fn history_cursor_decoder() -> decode.Decoder(Cursor) {
  use upper <- decode.field("upper", decode.int)
  use continuation_upper <- decode.field("continuation_upper", decode.int)
  use direction <- decode.field("direction", decode.string)
  use position <- decode.field("position", decode.int)
  use continuation_after <- decode.field("continuation_after", decode.int)
  use entry_offset <- decode.field("entry_offset", decode.int)
  use only_continuations <- decode.field("only_continuations", decode.bool)
  use rows <- decode.field("rows", decode.int)
  use hidden <- decode.optional_field("hidden", 0, decode.int)
  decode.success(Cursor(
    upper,
    continuation_upper,
    direction,
    position,
    continuation_after,
    entry_offset,
    only_continuations,
    rows,
    hidden,
  ))
}

pub fn token(
  secret: String,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
) -> json.Json {
  let value =
    json.object([
      #("upper", json.int(cursor.upper)),
      #("continuation_upper", json.int(cursor.continuation_upper)),
      #("direction", json.string(cursor.direction)),
      #("position", json.int(cursor.position)),
      #("continuation_after", json.int(cursor.continuation_after)),
      #("entry_offset", json.int(cursor.entry_offset)),
      #("only_continuations", json.bool(cursor.only_continuations)),
      #("rows", json.int(cursor.rows)),
      #("hidden", json.int(cursor.hidden)),
    ])
    |> json.to_string
  json.string(sdk_http_api.page_token(
    secret,
    "/sessions/" <> id <> "/history?" <> view <> ":" <> int.to_string(limit),
    value,
  ))
}

pub fn project(
  secret: String,
  ledger: store.Store,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
) -> Result(json.Json, sdk_http_api.Failure) {
  let direction = case cursor.direction {
    "before" -> conversation.Before(cursor.position)
    _ -> conversation.After(cursor.position)
  }
  use source <- result.try(
    conversation.read_range(
      ledger,
      conversation.Range(
        transcript.Snapshot(id, cursor.upper, cursor.continuation_upper),
        direction,
        cursor.rows,
        cursor.continuation_after,
      ),
    )
    |> result.map_error(refusal.unavailable),
  )
  let projected = projected_entries(source, cursor, view)
  let #(skipped, shown) = case cursor.direction, cursor.entry_offset {
    "before", 0 ->
      newest(
        list.take(projected, list.length(projected) - cursor.hidden),
        limit,
      )
    _, offset -> #(offset, list.drop(projected, offset) |> list.take(limit))
  }
  // A backwards page that starts inside a row continues with that row's
  // earlier entries: the older page reads the row again and leaves out the
  // entries from here on, which this page and newer ones show.
  let #(first_position, hidden) =
    older_position(cursor, shown, projected, skipped, source)

  let older = case
    source.has_older || skipped > 0 && cursor.direction == "before"
  {
    True ->
      token(
        secret,
        id,
        view,
        limit,
        Cursor(
          cursor.upper,
          cursor.continuation_upper,
          "before",
          first_position,
          0,
          0,
          False,
          limit,
          hidden,
        ),
      )
    False -> json.null()
  }
  let newer =
    newer_token(
      secret,
      id,
      view,
      limit,
      cursor,
      source,
      skipped + list.length(shown),
      list.length(projected),
    )
  let items = case view {
    "checkpoints" ->
      json.array(
        list.filter_map(shown, fn(entry) {
          history_projection.checkpoint(entry) |> option.to_result(Nil)
        }),
        fn(item) { item },
      )
    _ ->
      json.array(shown, history_projection.encode(
        id,
        _,
        262_144 / int.max(1, list.length(shown)),
      ))
  }
  Ok(
    json.object([
      #("items", items),
      #("older", older),
      #("newer", newer),
      #("high_water", json.int(cursor.upper)),
    ]),
  )
}

fn projected_entries(
  source: conversation.SourcePage,
  cursor: Cursor,
  view: String,
) -> List(history_projection.Entry) {
  let entries = history_projection.project(source)
  let entries = case cursor.only_continuations {
    True -> list.filter(entries, fn(entry) { entry.kind == "continuation" })
    False -> entries
  }
  case view {
    "checkpoints" ->
      list.filter(entries, fn(entry) { entry.checkpoint != None })
    _ -> entries
  }
}

fn older_position(
  cursor: Cursor,
  shown: List(history_projection.Entry),
  projected: List(history_projection.Entry),
  skipped: Int,
  source: conversation.SourcePage,
) -> #(Int, Int) {
  case cursor.direction, shown {
    "before", [first, ..] ->
      case list.drop(projected, skipped - 1) |> list.first, skipped > 0 {
        Ok(before), True if before.position == first.position -> #(
          first.position + 1,
          list.count(list.drop(projected, skipped), fn(entry) {
            entry.position == first.position
          }),
        )
        _, _ -> #(first.position, 0)
      }
    _, _ -> #(
      list.first(source.entries)
        |> result.map(fn(entry) { entry.source.seq })
        |> result.unwrap(cursor.position),
      0,
    )
  }
}

fn newer_token(
  secret: String,
  id: String,
  view: String,
  limit: Int,
  cursor: Cursor,
  source: conversation.SourcePage,
  end: Int,
  total: Int,
) -> json.Json {
  let last_position =
    list.last(source.entries)
    |> result.map(fn(entry) { entry.source.seq })
    |> result.unwrap(cursor.position)
  case end < total {
    True -> token(secret, id, view, limit, Cursor(..cursor, entry_offset: end))
    False ->
      case source.more_continuations {
        True -> {
          let after =
            list.last(source.continuations)
            |> result.map(fn(marker) { marker.order })
            |> result.unwrap(cursor.continuation_after)
          token(
            secret,
            id,
            view,
            limit,
            Cursor(
              ..cursor,
              continuation_after: after,
              entry_offset: 0,
              only_continuations: True,
              hidden: 0,
            ),
          )
        }
        False ->
          case source.has_newer {
            True ->
              token(
                secret,
                id,
                view,
                limit,
                Cursor(
                  cursor.upper,
                  cursor.continuation_upper,
                  "after",
                  last_position,
                  list.last(source.continuations)
                    |> result.map(fn(marker) { marker.order })
                    |> result.unwrap(cursor.continuation_after),
                  0,
                  False,
                  limit,
                  0,
                ),
              )
            False -> json.null()
          }
      }
  }
}

/// The newest `limit` entries of a backwards page and how many come before
/// them. A position cut in two is dropped whole, so the older page, which
/// starts before the first shown position, repeats nothing and skips nothing.
fn newest(
  projected: List(history_projection.Entry),
  limit: Int,
) -> #(Int, List(history_projection.Entry)) {
  let skipped = int.max(0, list.length(projected) - limit)
  let tail = list.drop(projected, skipped)
  case skipped, tail {
    0, _ | _, [] -> #(skipped, tail)
    _, [first, ..] -> {
      let cut =
        list.drop(projected, skipped - 1)
        |> list.first
        |> result.map(fn(before) { before.position == first.position })
        |> result.unwrap(False)
      let whole = case cut {
        True ->
          list.drop_while(tail, fn(entry) { entry.position == first.position })
        False -> tail
      }
      case whole {
        [] -> #(skipped, tail)
        _ -> #(list.length(projected) - list.length(whole), whole)
      }
    }
  }
}

/// The cursor a `token` of this session's `view` at `limit` carries, as
/// `token` wrote it.
pub fn cursor_of(
  secret: String,
  id: String,
  view: String,
  limit: Int,
  token: String,
) -> Result(Cursor, sdk_http_api.Failure) {
  use state <- result.try(
    sdk_http_api.page_state(
      secret,
      "/sessions/" <> id <> "/history?" <> view <> ":" <> int.to_string(limit),
      token,
    )
    |> result.replace_error(sdk_http_api.invalid(
      "history continuation does not belong to this view",
    )),
  )
  json.parse(state, history_cursor_decoder())
  |> result.replace_error(sdk_http_api.invalid("invalid history continuation"))
}

pub fn history(
  secret: String,
  storage: Result(store.Store, Refusal),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["view", "before", "after", "limit", "next"]),
    )
    use limit <- result.try(http_api.limit_parameter(parameters, 100))
    let view = list.key_find(parameters, "view") |> result.unwrap("entries")
    use _ <- result.try(
      case
        list.contains(["entries", "checkpoints"], view)
        && list.length(
          list.filter(parameters, fn(pair) {
            list.contains(["before", "after", "next"], pair.0)
          }),
        )
        <= 1
      {
        True -> Ok(Nil)
        False ->
          Error(sdk_http_api.invalid(
            "choose a history view and only one of before, after or next",
          ))
      },
    )
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use _ <- result.try(
      session_lookup.info(storage.host(ledger), id)
      |> result.map_error(refusal.failure),
    )
    use cursor <- result.try(case list.key_find(parameters, "next") {
      Ok(token) -> cursor_of(secret, id, view, limit, token)
      Error(_) -> {
        use snapshot <- result.try(
          history.snapshot(storage.host(ledger), id)
          |> result.map_error(refusal.unavailable),
        )
        use position <- result.try(sdk_http_api.integer_parameter(
          parameters,
          case list.key_find(parameters, "after") {
            Ok(_) -> "after"
            _ -> "before"
          },
          snapshot.upper + 1,
          9_007_199_254_740_991,
        ))
        Ok(Cursor(
          snapshot.upper,
          snapshot.continuation_upper,
          case list.key_find(parameters, "after") {
            Ok(_) -> "after"
            _ -> "before"
          },
          position,
          0,
          0,
          False,
          limit,
          0,
        ))
      }
    })
    use page <- result.try(project(secret, ledger, id, view, limit, cursor))
    Ok(sdk_http_api.reply(200, page))
  }
  http_api.answer(outcome)
}

pub fn content(
  secret: String,
  storage: Result(store.Store, Refusal),
  id: String,
  entry_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(http_api.json_parameters(req, ["next"]))
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use entry <- result.try(history_entry(ledger, id, entry_id))
    let revision = etag.strong(entry_id)
    use cursor <- result.try(content_cursor(
      secret,
      req.path,
      entry_id,
      revision,
      parameters,
    ))
    // Image fields are served whole by `image`, never as pages here.
    let parts =
      list.filter(entry.parts, fn(part) {
        case part {
          history_projection.Image(..) -> False
          _ -> True
        }
      })
    use page <- result.try(case list.drop(parts, cursor.0), cursor {
      [], #(0, 0) -> Ok(None)
      [], _ ->
        Error(
          refusal.failure(refusal.ContentUnknown("entry content was not found")),
        )
      [part, ..], _ -> {
        use #(field, text) <- result.try(stored_text(ledger, id, part))
        use sliced <- result.try(
          text
          |> result.try(sdk_http_api.content_slice(_, cursor.1, 262_144))
          |> result.replace_error(
            refusal.failure(refusal.ContentUnavailable(
              "entry content is unavailable",
            )),
          ),
        )
        Ok(Some(#(field, sliced)))
      }
    })
    let parts_json = case page {
      None -> []
      Some(#(field, sliced)) -> [
        json.object([
          #("field", json.string(field)),
          #("offset_bytes", json.int(cursor.1)),
          #("encoding", json.string("utf8")),
          #("text", json.string(sliced.0)),
          #("complete", json.bool(sliced.2)),
        ]),
      ]
    }
    let next_state = case page {
      Some(#(_, #(_, offset, False))) -> #(cursor.0, offset)
      _ -> #(cursor.0 + 1, 0)
    }
    let next = case next_state.0 < list.length(parts) {
      False -> json.null()
      True ->
        json.string(sdk_http_api.page_token(
          secret,
          req.path <> revision,
          json.object([
            #("part", json.int(next_state.0)),
            #("offset", json.int(next_state.1)),
          ])
            |> json.to_string,
        ))
    }
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("entry_id", json.string(entry_id)),
        #("parts", json.array(parts_json, fn(value) { value })),
        #("next", next),
      ]),
    ))
  }
  http_api.answer(outcome)
}

fn content_cursor(
  secret: String,
  path: String,
  entry_id: String,
  revision: String,
  parameters: List(#(String, String)),
) -> Result(#(Int, Int), sdk_http_api.Failure) {
  case list.key_find(parameters, "next") {
    Error(_) -> Ok(#(0, 0))
    Ok(token) -> {
      use state <- result.try(
        sdk_http_api.page_state(secret, path <> revision, token)
        |> result.lazy_or(fn() {
          let legacy = etag.strong(json.to_string(json.string(entry_id)))
          sdk_http_api.page_state(secret, path <> legacy, token)
        })
        |> result.replace_error(sdk_http_api.invalid(
          "content continuation does not belong to this entry",
        )),
      )
      json.parse(state, {
        use part <- decode.field("part", decode.int)
        use offset <- decode.field("offset", decode.int)
        decode.success(#(part, offset))
      })
      |> result.replace_error(sdk_http_api.invalid(
        "invalid content continuation",
      ))
    }
  }
}

/// The most entries one batched content read may name.
const content_batch_entries = 200

/// Encoded bytes of parts one batch page carries. Escaping can double a piece
/// of quotes or control characters, so the page stays at half the response
/// limit and the walk stops before it is full.
const content_batch_bytes = 524_288

pub type ContentCursor {
  ContentCursor(entry: Int, part: Int, offset: Int)
}

fn content_cursor_decoder() -> decode.Decoder(ContentCursor) {
  use entry <- decode.field("entry", decode.int)
  use part <- decode.field("part", decode.int)
  use offset <- decode.field("offset", decode.int)
  decode.success(ContentCursor(entry, part, offset))
}

/// The stored text of several entries' content fields in one walk: a history
/// page whose entries are mostly references costs one request per byte
/// budget instead of one per entry. `entries` is comma separated, in the order
/// the page names them; image fields stay out, as in the single-entry route.
pub fn contents(
  secret: String,
  storage: Result(store.Store, Refusal),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["entries", "next"]),
    )
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use _ <- result.try(
      session_lookup.info(storage.host(ledger), id)
      |> result.map_error(refusal.failure),
    )
    use ids <- result.try(content_entry_ids(parameters))
    // One continuation belongs to one set of entries.
    let binding = req.path <> etag.strong(string.join(ids, ","))
    use cursor <- result.try(case list.key_find(parameters, "next") {
      Error(_) -> Ok(ContentCursor(0, 0, 0))
      Ok(token) -> {
        use state <- result.try(
          sdk_http_api.page_state(secret, binding, token)
          |> result.replace_error(sdk_http_api.invalid(
            "content continuation does not belong to these entries",
          )),
        )
        json.parse(state, content_cursor_decoder())
        |> result.replace_error(sdk_http_api.invalid(
          "invalid content continuation",
        ))
      }
    })
    use entries <- result.try(
      list.try_map(ids, fn(entry_id) {
        use entry <- result.try(history_entry(ledger, id, entry_id))
        Ok(#(entry_id, text_parts(entry.parts)))
      }),
    )
    use #(parts, next) <- result.try(content_walk(
      ledger,
      id,
      entries,
      cursor,
      [],
      0,
    ))
    let token = case next {
      None -> json.null()
      Some(cursor) ->
        json.string(sdk_http_api.page_token(
          secret,
          binding,
          json.object([
            #("entry", json.int(cursor.entry)),
            #("part", json.int(cursor.part)),
            #("offset", json.int(cursor.offset)),
          ])
            |> json.to_string,
        ))
    }
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("parts", json.array(parts, fn(part) { part })),
        #("next", token),
      ]),
    ))
  }
  http_api.answer(outcome)
}

fn content_entry_ids(
  parameters: List(#(String, String)),
) -> Result(List(String), sdk_http_api.Failure) {
  let invalid =
    sdk_http_api.invalid(
      "entries names the history entries to read, comma separated",
    )
  use raw <- result.try(
    list.key_find(parameters, "entries")
    |> result.replace_error(invalid),
  )
  let ids = string.split(raw, ",")
  case list.length(ids) <= content_batch_entries {
    False -> Error(invalid)
    True ->
      case
        list.any(ids, fn(entry_id) {
          entry_id == "" || scalars.length(entry_id) > 128
        })
      {
        True -> Error(invalid)
        False -> Ok(ids)
      }
  }
}

fn text_parts(
  parts: List(history_projection.Part),
) -> List(history_projection.Part) {
  list.filter(parts, fn(part) {
    case part {
      history_projection.Image(..) -> False
      _ -> True
    }
  })
}

/// Serve parts in entry order from `cursor` until the byte budget is spent.
fn content_walk(
  ledger: store.Store,
  id: String,
  entries: List(#(String, List(history_projection.Part))),
  cursor: ContentCursor,
  kept: List(json.Json),
  used: Int,
) -> Result(#(List(json.Json), Option(ContentCursor)), sdk_http_api.Failure) {
  case list.drop(entries, cursor.entry) {
    [] -> Ok(#(list.reverse(kept), None))
    [#(entry_id, parts), ..] ->
      case list.drop(parts, cursor.part) {
        [] ->
          content_walk(
            ledger,
            id,
            entries,
            ContentCursor(cursor.entry + 1, 0, 0),
            kept,
            used,
          )
        [part, ..] ->
          content_walk_part(
            ledger,
            id,
            entries,
            entry_id,
            part,
            cursor,
            kept,
            used,
          )
      }
  }
}

fn content_walk_part(
  ledger: store.Store,
  id: String,
  entries: List(#(String, List(history_projection.Part))),
  entry_id: String,
  part: history_projection.Part,
  cursor: ContentCursor,
  kept: List(json.Json),
  used: Int,
) -> Result(#(List(json.Json), Option(ContentCursor)), sdk_http_api.Failure) {
  use #(field, text) <- result.try(stored_text(ledger, id, part))
  use #(piece, next_offset, complete) <- result.try(
    text
    |> result.try(sdk_http_api.content_slice(_, cursor.offset, 262_144))
    |> result.replace_error(
      refusal.failure(refusal.ContentUnavailable("entry content is unavailable")),
    ),
  )
  let encoded =
    json.object([
      #("entry_id", json.string(entry_id)),
      #("field", json.string(field)),
      #("offset_bytes", json.int(cursor.offset)),
      #("encoding", json.string("utf8")),
      #("text", json.string(piece)),
      #("complete", json.bool(complete)),
    ])
  let size = sdk_http_api.encoded_size(encoded)
  case used > 0 && used + size > content_batch_bytes {
    True ->
      Ok(#(
        list.reverse(kept),
        Some(ContentCursor(cursor.entry, cursor.part, cursor.offset)),
      ))
    False -> {
      let following = case complete {
        True -> ContentCursor(cursor.entry, cursor.part + 1, 0)
        False -> ContentCursor(cursor.entry, cursor.part, next_offset)
      }
      content_walk(
        ledger,
        id,
        entries,
        following,
        [encoded, ..kept],
        used + size,
      )
    }
  }
}

/// A part's field name and stored UTF-8, read from the entry a reference
/// names. Images and unresolved references have no text.
fn stored_text(
  ledger: store.Store,
  id: String,
  part: history_projection.Part,
) -> Result(#(String, Result(String, String)), sdk_http_api.Failure) {
  case part {
    history_projection.Reference(field, source_id, _) -> {
      use source <- result.try(history_entry(ledger, id, source_id))
      list.find(source.parts, fn(part) { part.field == field })
      |> result.map(fn(part) { #(field, part_text(part)) })
      |> result.replace_error(
        refusal.failure(refusal.ContentUnavailable(
          "associated tool content is unavailable",
        )),
      )
    }
    _ -> Ok(#(part.field, part_text(part)))
  }
}

fn part_text(part: history_projection.Part) -> Result(String, String) {
  case part {
    history_projection.Text(_, text) -> Ok(text)
    history_projection.Value(_, value) | history_projection.Trace(_, value) ->
      Ok(json.to_string(value))
    history_projection.Image(..) | history_projection.Reference(..) ->
      Error("part has no stored text")
  }
}

fn edge_parameter(
  fields: List(#(String, String)),
) -> Result(Option(Int), sdk_http_api.Failure) {
  case list.key_find(fields, "edge") {
    Error(_) -> Ok(None)
    Ok("256") -> Ok(Some(256))
    Ok("512") -> Ok(Some(512))
    Ok("1024") -> Ok(Some(1024))
    Ok(_) -> Error(sdk_http_api.invalid("edge must be 256, 512, or 1024"))
  }
}

fn fitted_image(
  ledger: store.Store,
  image: types.Image,
  bytes: BitArray,
  requested_edge: Option(Int),
) -> #(String, BitArray) {
  let #(mime, width, height, _) = types.image_meta(image)
  case requested_edge {
    Some(edge) if width > edge || height > edge ->
      fit_image_to_edge(ledger, image, mime, bytes, edge)
    _ -> #(mime, bytes)
  }
}

fn fit_image_to_edge(
  ledger: store.Store,
  image: types.Image,
  mime: String,
  bytes: BitArray,
  edge: Int,
) -> #(String, BitArray) {
  case types.image_data(image) {
    types.StoredData(hash:, ..) ->
      case stored_images.thumbnail(ledger, hash, edge) {
        Ok(Some(cached)) -> cached
        Ok(None) | Error(_) ->
          case renderer.fit_webp_bytes(bytes, edge) {
            Ok(#(fitted_mime, fitted_bytes, _, _, _)) -> {
              let _saved =
                stored_images.save_thumbnail(
                  ledger,
                  hash,
                  edge,
                  fitted_mime,
                  fitted_bytes,
                )
              #(fitted_mime, fitted_bytes)
            }
            Error(_) -> #(mime, bytes)
          }
      }
    types.InlineData(_) ->
      case renderer.fit_webp_bytes(bytes, edge) {
        Ok(#(fitted_mime, fitted_bytes, _, _, _)) -> #(
          fitted_mime,
          fitted_bytes,
        )
        Error(_) -> #(mime, bytes)
      }
  }
}

/// One image field's decoded bytes with its own MIME type, optionally fitted to
/// an `edge` bound (256, 512, or 1024 px) when larger.
pub fn image(
  storage: Result(store.Store, Refusal),
  id: String,
  entry_id: String,
  field: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use fields <- result.try(sdk_http_api.parameters(req, ["edge"]))
    use edge <- result.try(edge_parameter(fields))
    use ledger <- result.try(storage |> result.map_error(refusal.failure))
    use entry <- result.try(history_entry(ledger, id, entry_id))
    use image <- result.try(
      list.find_map(entry.parts, fn(part) {
        case part {
          history_projection.Image(key, image) if key == field -> Ok(image)
          _ -> Error(Nil)
        }
      })
      |> result.replace_error(
        refusal.failure(refusal.ContentUnknown("entry image was not found")),
      ),
    )
    use bytes <- result.try(
      images.bytes(storage.host(ledger), image)
      |> result.replace_error(
        refusal.failure(refusal.ContentUnavailable("entry image is unavailable")),
      ),
    )
    let #(mime, body) = fitted_image(ledger, image, bytes, edge)
    // a fitted picture is a rendering. a range would index the wrong bytes.
    let selection = case edge, types.media_kind(image) {
      Some(_), types.Picture -> byte_range.Whole
      _, _ -> ranged(req, bit_array.byte_size(body))
    }
    let size = int.to_string(bit_array.byte_size(body))
    let response = case selection {
      byte_range.Whole ->
        response.new(200)
        |> response.set_header("content-type", mime)
        |> response.set_body(body)
      byte_range.Part(first:, last:) ->
        response.new(206)
        |> response.set_header("content-type", mime)
        |> response.set_header(
          "content-range",
          "bytes "
            <> int.to_string(first)
            <> "-"
            <> int.to_string(last)
            <> "/"
            <> size,
        )
        |> response.set_body(
          bit_array.slice(body, first, last - first + 1) |> result.unwrap(<<>>),
        )
      byte_range.Unsatisfiable ->
        response.new(416)
        |> response.set_header("content-range", "bytes */" <> size)
        |> response.set_body(<<>>)
    }
    Ok(
      response
      |> response.set_header("cache-control", "no-store")
      |> response.set_header("accept-ranges", "bytes")
      |> response.map(fn(body) { mist.Bytes(bytes_tree.from_bit_array(body)) }),
    )
  }
  http_api.answer(outcome)
}

/// safari only plays video from a server that answers byte ranges. this
/// response carries no validator, so no `If-Range` matches it, and RFC 9110
/// then has the range ignored.
fn ranged(req: request.Request(BitArray), size: Int) -> byte_range.Selection {
  case request.get_header(req, "range"), request.get_header(req, "if-range") {
    Ok(range), Error(Nil) -> byte_range.select(range, size)
    _, _ -> byte_range.Whole
  }
}

fn history_entry(
  ledger: store.Store,
  id: String,
  entry_id: String,
) -> Result(history_projection.Entry, sdk_http_api.Failure) {
  use snapshot <- result.try(
    history.snapshot(storage.host(ledger), id)
    |> result.map_error(refusal.unavailable),
  )
  use _ <- result.try(
    session_lookup.info(storage.host(ledger), id)
    |> result.map_error(refusal.failure),
  )
  case entry_id {
    "continue-" <> input_id -> {
      use marker <- result.try(
        conversation.continuation(ledger, id, input_id)
        |> result.map_error(refusal.unavailable),
      )
      use marker <- result.try(option.to_result(
        marker,
        refusal.failure(refusal.EntryUnknown),
      ))
      Ok(
        history_projection.Entry(
          entry_id,
          marker.position,
          "continuation",
          marker.turn_id,
          Some(marker.input_id),
          marker.timestamp,
          [history_projection.Text("text", marker.display.text)],
          None,
          None,
          None,
          None,
          False,
          None,
          "continue",
          None,
          None,
          [],
        ),
      )
    }
    _ -> {
      use position <- result.try(
        string.split(entry_id, "-")
        |> list.first
        |> result.try(int.parse)
        |> result.replace_error(refusal.failure(refusal.EntryUnknown)),
      )
      use source <- result.try(
        conversation.read_range(
          ledger,
          conversation.Range(snapshot, conversation.After(position - 1), 1, 0),
        )
        |> result.map_error(refusal.unavailable),
      )
      history_projection.project(source)
      |> list.find(fn(entry) { entry.id == entry_id })
      |> result.replace_error(refusal.failure(refusal.EntryUnknown))
    }
  }
}
