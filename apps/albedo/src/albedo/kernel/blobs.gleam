//// Clips a kernel sends as raw bytes, in parts ahead of the frame that
//// names them (`send_blob` in `albedo_link.py`). Each part is a sequenced
//// `blob` frame with its cell's `id`, the clip's sha256 `digest`, `part` and
//// `parts`; `wire.decode` puts its bytes in `data`. A cell's result, the
//// `cells.finish` call journaling one, or a claim's `done` names a clip
//// among its images as `{"clip": digest}`, with the `fps` a video asks for,
//// and `resolve` puts the clip's base64 there, as `{"data": base64, "fps": N}`
//// when it has one, or `{"error": reason}` when its parts did not all arrive.
////
//// Parts the kernel saw acknowledged are gone from its outbox, but it keeps
//// the clips it sent last and sends their parts again ahead of a claim's
//// `done`, a replayed result, or a resent `cells.finish`. A clip it no longer
//// keeps, or whose parts an outbox that overflowed while detached dropped,
//// is short: its later parts are dropped as they come, and the result that
//// names it reads it as an image error.

import albedo/kernel/cell_status
import albedo/kernel/frame.{type Frame, Frame}
import albedo_bytes/scalars
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

/// matches the kernel's outbox (OUTBOX_BYTES), the most it can resend
const limit = 67_108_864

pub opaque type Blobs {
  Blobs(held: Dict(#(String, String), Held), size: Int, next: Int)
}

type Held {
  Held(parts: Int, data: List(BitArray), got: Int, size: Int, order: Int)
}

pub fn new() -> Blobs {
  Blobs(held: dict.new(), size: 0, next: 0)
}

pub fn size(blobs: Blobs) -> Int {
  blobs.size
}

/// a part out of order drops its clip, and part 0 starts it over
pub fn add(blobs: Blobs, body: Dynamic) -> Blobs {
  let part = {
    use id <- decode.field("id", decode.string)
    use digest <- decode.field("digest", decode.string)
    use index <- decode.field("part", decode.int)
    use parts <- decode.field("parts", decode.int)
    use data <- decode.field("data", decode.bit_array)
    decode.success(#(#(id, digest), index, parts, data))
  }
  case decode.run(body, part) {
    Error(_) -> blobs
    Ok(#(key, index, parts, data)) -> {
      let previous = dict.get(blobs.held, key)
      let blobs = drop(blobs, key)
      let size = bit_array.byte_size(data)
      let next = case index, previous {
        0, _ if parts > 0 -> Some(Held(parts, [data], 1, size, blobs.next))
        _, Ok(held) if held.got == index && held.parts == parts ->
          Some(
            Held(
              ..held,
              data: [data, ..held.data],
              got: index + 1,
              size: held.size + size,
            ),
          )
        _, _ -> None
      }
      case next {
        None -> blobs
        Some(held) if held.got > held.parts -> blobs
        Some(held) ->
          bound(Blobs(
            held: dict.insert(blobs.held, key, held),
            size: blobs.size + held.size,
            next: blobs.next + 1,
          ))
      }
    }
  }
}

/// a cell that ends drops the parts its images never named
pub fn resolve(blobs: Blobs, received: Frame) -> #(Frame, Blobs) {
  let outcome = {
    use id <- decode.field("id", decode.string)
    use images <- decode.optional_field(
      "images",
      [],
      decode.list(decode.dynamic),
    )
    decode.success(#(id, images))
  }
  case outcome_at(received) {
    None -> #(received, blobs)
    Some(#(path, ends)) ->
      case decode.run(received.body, decode.at(path, outcome)) {
        Error(_) -> #(received, blobs)
        Ok(#(id, images)) -> {
          let #(blobs, placed) =
            list.map_fold(images, blobs, fn(blobs, image) {
              place(blobs, id, image)
            })
          let blobs = case ends {
            True -> forget(blobs, id)
            False -> blobs
          }
          case placed == images {
            True -> #(received, blobs)
            False -> {
              let body =
                update(received.body, path, fn(outcome) {
                  maps_put(
                    dynamic.string("images"),
                    dynamic.list(placed),
                    outcome,
                  )
                })
              #(Frame(..received, body:), blobs)
            }
          }
        }
      }
  }
}

/// a backgrounded cell is not over. its parts stay held
fn outcome_at(received: Frame) -> Option(#(List(String), Bool)) {
  case received.kind {
    frame.Done(status) -> Some(#([], status != Some(cell_status.Backgrounded)))
    frame.Answer(frame.CellClaim) -> Some(#(["done"], False))
    frame.Call ->
      case decode.run(received.body, decode.at(["method"], decode.string)) {
        Ok("cells.finish") -> Some(#(["args", "outcome"], True))
        _ -> None
      }
    _ -> None
  }
}

fn place(blobs: Blobs, id: String, image: Dynamic) -> #(Blobs, Dynamic) {
  case decode.run(image, decode.at(["clip"], decode.string)) {
    Error(_) -> #(blobs, image)
    Ok(digest) -> {
      let key = #(id, digest)
      let placed = case dict.get(blobs.held, key) {
        Ok(held) if held.got == held.parts -> {
          let data =
            list.reverse(held.data)
            |> bit_array.concat
            |> bit_array.base64_encode(True)
            |> dynamic.string
          case decode.run(image, decode.at(["fps"], decode.dynamic)) {
            Ok(fps) ->
              dynamic.properties([
                #(dynamic.string("data"), data),
                #(dynamic.string("fps"), fps),
              ])
            Error(_) -> data
          }
        }
        _ ->
          dynamic.properties([
            #(
              dynamic.string("error"),
              dynamic.string(
                "clip "
                <> scalars.take(digest, 12)
                <> " did not reach albedo whole; show it again",
              ),
            ),
          ])
      }
      #(drop(blobs, key), placed)
    }
  }
}

fn forget(blobs: Blobs, id: String) -> Blobs {
  dict.keys(blobs.held)
  |> list.filter(fn(key) { key.0 == id })
  |> list.fold(blobs, drop)
}

fn drop(blobs: Blobs, key: #(String, String)) -> Blobs {
  case dict.get(blobs.held, key) {
    Ok(held) ->
      Blobs(
        ..blobs,
        held: dict.delete(blobs.held, key),
        size: blobs.size - held.size,
      )
    Error(Nil) -> blobs
  }
}

fn bound(blobs: Blobs) -> Blobs {
  use <- bool.guard(blobs.size <= limit, blobs)
  let oldest =
    dict.to_list(blobs.held)
    |> list.sort(fn(a, b) { int.compare({ a.1 }.order, { b.1 }.order) })
    |> list.first
  case oldest {
    Ok(#(key, _)) -> bound(drop(blobs, key))
    Error(Nil) -> blobs
  }
}

fn update(
  value: Dynamic,
  path: List(String),
  change: fn(Dynamic) -> Dynamic,
) -> Dynamic {
  case path {
    [] -> change(value)
    [name, ..rest] ->
      case decode.run(value, decode.at([name], decode.dynamic)) {
        Ok(inner) ->
          maps_put(dynamic.string(name), update(inner, rest, change), value)
        Error(_) -> value
      }
  }
}

@external(erlang, "maps", "put")
fn maps_put(key: Dynamic, value: Dynamic, map: Dynamic) -> Dynamic
