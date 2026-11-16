//// A request body as the streaming transport writes it. A body is encoded
//// JSON iodata that may hold stored-image placeholders, read only while the
//// body is written so at most one image payload is held at a time, and one
//// streaming attestation marker, whose digest covers every byte around it.
////
//// `albedo_openai_transport.erl` tells each untyped iodata term apart. This
//// module walks the body into a typed plan and owns what a plan means: its
//// placeholder rules, its length on the wire, whether it may be compressed,
//// how it is written, and the bytes it stands for.
////
//// Invariants: nothing placeholder-bearing may follow the attestation
//// marker, and its `emit` returns exactly as many bytes as its placeholder.

import albedo/openai_api/connect.{type Transport}
import albedo/openai_api/socket.{type Socket}
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/string
import gleam/string_tree.{type StringTree}

/// What the walk found in a body.
type Plan {
  /// No placeholders: the body is written as it is.
  Plain
  /// Data runs and placeholders in order, the body's length on the wire, and
  /// its marker.
  Segmented(segments: List(Segment), length: Int, marker: Marker)
}

type Segment {
  /// In-memory iodata.
  Data(bytes: Dynamic)
  /// A stored image of `size` bytes, read when it is written.
  Image(size: Int, read: fn() -> Result(String, Nil))
  /// Where the attestation's digits go, `placeholder`'s size.
  Attest(emit: fn(Dynamic) -> BitArray, placeholder: BitArray)
}

type Marker {
  NoMarker
  Images
  Attestation(
    init: fn() -> Dynamic,
    update: fn(Dynamic, Dynamic) -> Dynamic,
    emit: fn(Dynamic) -> BitArray,
    placeholder: BitArray,
  )
}

/// The attestation digest's state while a body is written: not attested,
/// fed every byte so far, or emitted.
type Hasher {
  Unhashed
  Hashing(update: fn(Dynamic, Dynamic) -> Dynamic, state: Dynamic)
  Done
}

/// A body ready to write.
pub opaque type Prepared {
  PlainBody(body: StringTree)
  SegmentedBody(segments: List(Segment), hasher: Hasher)
}

/// Why a body could not be written.
pub type WriteFailure {
  /// The socket refused bytes.
  SendError(reason: Dynamic)
  /// A stored image could not be read.
  BodyFailed(why: String)
}

/// The body's length on the wire and the form `write` sends, or why the body
/// breaks a placeholder rule.
pub fn prepare(body: StringTree) -> Result(#(Int, Prepared), String) {
  case segments(body) {
    Ok(Plain) -> Ok(#(iolist_size(body), PlainBody(body)))
    Ok(Segmented(segments, length, marker)) ->
      Ok(#(length, SegmentedBody(segments, hasher(marker))))
    Error(why) -> Error(why)
  }
}

/// Whether a body may be compressed: it holds no stored image and is valid.
/// Compressing a stored image would hold every image in memory at once.
pub fn compressible(body: StringTree) -> Bool {
  case segments(body) {
    Ok(Plain) -> True
    Ok(Segmented(segments, ..)) ->
      !list.any(segments, fn(segment) {
        case segment {
          Image(..) -> True
          _ -> False
        }
      })
    Error(_) -> False
  }
}

/// Writes the body. Each send returns once the socket has taken its
/// segment, so at most one image payload is held at a time.
pub fn write(
  transport: Transport,
  connected: Socket,
  body: Prepared,
) -> Result(Nil, WriteFailure) {
  let send = fn(data: Dynamic) {
    case socket.send(transport, connected, coerce(data)) {
      Ok(Nil) -> Ok(Nil)
      Error(reason) -> Error(SendError(reason))
    }
  }
  case body {
    PlainBody(body) -> send(coerce(body))
    SegmentedBody(segments, hasher) -> write_segments(send, segments, hasher)
  }
}

fn write_segments(
  send: fn(Dynamic) -> Result(Nil, WriteFailure),
  segments: List(Segment),
  hasher: Hasher,
) -> Result(Nil, WriteFailure) {
  case segments {
    [] -> Ok(Nil)
    [Data(data), ..rest] ->
      case send(data) {
        Ok(Nil) -> write_segments(send, rest, feed(hasher, data))
        Error(failure) -> Error(failure)
      }
    [Image(size, read), ..rest] ->
      case read_payload(size, read) {
        Error(why) -> Error(BodyFailed(why))
        Ok(payload) ->
          case send(coerce(payload)) {
            Ok(Nil) -> write_segments(send, rest, feed(hasher, coerce(payload)))
            Error(failure) -> Error(failure)
          }
      }
    [Attest(emit, placeholder), ..rest] ->
      case send(coerce(marker_value(emit, placeholder, rest, hasher))) {
        Ok(Nil) -> write_segments(send, rest, Done)
        Error(failure) -> Error(failure)
      }
  }
}

/// The exact bytes sent over the wire, with payloads read and the marker
/// spliced, or why they cannot be produced.
pub fn materialize(body: StringTree) -> Result(BitArray, String) {
  let materialized =
    albedo_protect.rescue(fn() {
      case segments(body) {
        Ok(Plain) -> Ok(iolist_to_binary(coerce(body)))
        Ok(Segmented(segments, _, marker)) -> fold(segments, hasher(marker), [])
        Error(why) -> Error(why)
      }
    })
  case materialized {
    Ok(result) -> result
    Error(_) -> Error("a body could not be materialized")
  }
}

fn fold(
  segments: List(Segment),
  hasher: Hasher,
  out: List(Dynamic),
) -> Result(BitArray, String) {
  case segments {
    [] -> Ok(iolist_to_binary(coerce(list.reverse(out))))
    [Data(data), ..rest] -> fold(rest, feed(hasher, data), [data, ..out])
    [Image(size, read), ..rest] ->
      case read_payload(size, read) {
        Ok(payload) ->
          fold(rest, feed(hasher, coerce(payload)), [coerce(payload), ..out])
        Error(why) -> Error(why)
      }
    [Attest(emit, placeholder), ..rest] -> {
      let value = marker_value(emit, placeholder, rest, hasher)
      fold(rest, Done, [coerce(value), ..out])
    }
  }
}

/// A plain body as one binary: a retry keeps it off the heap, not as the
/// encoder's many small pieces. A segmented body stays as it is.
pub fn compact(body: StringTree) -> StringTree {
  case albedo_protect.rescue(fn() { iolist_to_binary(coerce(body)) }) {
    Ok(bytes) -> coerce(bytes)
    Error(crash) ->
      case crash.reason == atom.to_dynamic(atom.create("badarg")) {
        True -> body
        False -> albedo_protect.raise(crash)
      }
  }
}

fn hasher(marker: Marker) -> Hasher {
  case marker {
    NoMarker | Images -> Unhashed
    Attestation(init:, update:, ..) -> Hashing(update, init())
  }
}

fn feed(hasher: Hasher, data: Dynamic) -> Hasher {
  case hasher {
    Hashing(update, state) -> Hashing(update, update(state, data))
    _ -> hasher
  }
}

/// The marker's digits. The walk guarantees that only in-memory data
/// segments follow the marker, so the digest covers them before they are
/// written.
fn marker_value(
  emit: fn(Dynamic) -> BitArray,
  placeholder: BitArray,
  rest: List(Segment),
  hasher: Hasher,
) -> BitArray {
  let assert Hashing(update, state) = hasher
    as "an attestation marker without its digest"
  let tail =
    list.filter_map(rest, fn(segment) {
      case segment {
        Data(data) -> Ok(data)
        _ -> Error(Nil)
      }
    })
  emit(update(update(state, coerce(placeholder)), coerce(tail)))
}

fn read_payload(
  size: Int,
  read: fn() -> Result(String, Nil),
) -> Result(String, String) {
  case read() {
    Ok(payload) ->
      case string.byte_size(payload) == size {
        True -> Ok(payload)
        False -> Error(damaged)
      }
    Error(Nil) -> Error(damaged)
  }
}

const damaged = "a stored image payload is missing or damaged"

/// One term of a body's iodata, as `albedo_openai_transport:piece/1` tells
/// it apart.
type Piece {
  /// A binary or a byte, kept as the term it was, and its size.
  Bytes(term: Dynamic, size: Int)
  /// A list cell; its tail may be a binary, as iodata allows.
  Cons(head: Dynamic, tail: Dynamic)
  Empty
  StoredImage(size: Int, read: fn() -> Result(String, Nil))
  AttestMarker(
    init: fn() -> Dynamic,
    update: fn(Dynamic, Dynamic) -> Dynamic,
    emit: fn(Dynamic) -> BitArray,
    placeholder: BitArray,
  )
}

/// The walk so far: the current data run (reversed), the finished segments
/// (reversed), the length on the wire, and the marker.
type Walk {
  Walk(current: List(Dynamic), done: List(Segment), length: Int, marker: Marker)
}

fn segments(body: StringTree) -> Result(Plan, String) {
  case walk(coerce(body), Walk([], [], 0, NoMarker)) {
    Error(why) -> Error(why)
    Ok(Walk(marker: NoMarker, ..)) -> Ok(Plain)
    Ok(Walk(current, done, length, marker)) ->
      Ok(Segmented(list.reverse(flush(current, done)), length, marker))
  }
}

fn walk(term: Dynamic, state: Walk) -> Result(Walk, String) {
  case piece(term) {
    Bytes(term, size) ->
      Ok(
        Walk(
          ..state,
          current: [term, ..state.current],
          length: state.length + size,
        ),
      )
    Empty -> Ok(state)
    Cons(head, tail) ->
      case walk(head, state) {
        Ok(state) -> walk(tail, state)
        Error(why) -> Error(why)
      }
    StoredImage(size, read) ->
      case state.marker {
        Attestation(..) ->
          Error("a stored image cannot follow an attestation marker")
        NoMarker | Images ->
          Ok(Walk(
            current: [],
            done: [Image(size, read), ..flush(state.current, state.done)],
            length: state.length + size,
            marker: Images,
          ))
      }
    AttestMarker(init, update, emit, placeholder) ->
      case state.marker {
        Attestation(..) ->
          Error("a body may carry at most one attestation marker")
        NoMarker | Images ->
          Ok(Walk(
            current: [],
            done: [
              Attest(emit, placeholder),
              ..flush(state.current, state.done)
            ],
            length: state.length + bit_array_size(placeholder),
            marker: Attestation(init, update, emit, placeholder),
          ))
      }
  }
}

fn flush(current: List(Dynamic), done: List(Segment)) -> List(Segment) {
  case current {
    [] -> done
    _ -> [Data(coerce(list.reverse(current))), ..done]
  }
}

@external(erlang, "albedo_openai_transport", "piece")
fn piece(term: Dynamic) -> Piece

@external(erlang, "erlang", "byte_size")
fn bit_array_size(bytes: BitArray) -> Int

@external(erlang, "erlang", "iolist_size")
fn iolist_size(body: StringTree) -> Int

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
