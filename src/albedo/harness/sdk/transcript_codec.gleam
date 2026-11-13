//// The stored transcript row format, shared by history reads and the daemon's
//// transcript writes. Packed rows are foreign data. Decoding validates them and
//// attaches lazy image payload readers; it does not fetch stored images.

import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/option.{type Option, Some}
import gleam/result
import sqlight

/// A transcript row as source reads select it: seq, payload, timestamp,
/// provider, thought_ms, phase, stamped.
pub type SourceRow =
  #(
    Int,
    BitArray,
    Option(Int),
    Option(String),
    Option(Int),
    Option(String),
    Bool,
  )

/// Decodes the columns `seq,payload,timestamp,provider,thought_ms,phase,stamped`.
pub fn source_row() -> decode.Decoder(SourceRow) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  use timestamp <- decode.field(2, decode.optional(decode.int))
  use provider <- decode.field(3, decode.optional(decode.string))
  use thought_ms <- decode.field(4, decode.optional(decode.int))
  use phase <- decode.field(5, decode.optional(decode.string))
  use stamped <- decode.field(6, sqlight.decode_bool())
  decode.success(#(
    seq,
    payload,
    timestamp,
    provider,
    thought_ms,
    phase,
    stamped,
  ))
}

/// One selected transcript row as its entry, keeping the row's source
/// reference and metadata. An undecodable payload is an invalid saved item.
pub fn sourced_entry(
  session: String,
  row: SourceRow,
  read: fn(String) -> Result(String, Nil),
) -> Result(transcript.SourcedEntry, String) {
  use input <- result.try(
    unpack(row.1, read)
    |> result.replace_error("invalid saved transcript item"),
  )
  Ok(transcript.SourcedEntry(
    transcript.SourceRef(session, row.0),
    transcript.Entry(
      input,
      row.2,
      row.3,
      row.4,
      Some(transcript.SourceRef(session, row.0)),
      row.5,
      row.6,
    ),
  ))
}

/// Pack one transcript input. A replay item is stored without its JSON.
@external(erlang, "albedo_transcript_codec", "pack")
pub fn pack(input: types.Input) -> BitArray

/// Pack an image fit row: its note, the source payload hash, and the fitted
/// image, which must already be stored.
@external(erlang, "albedo_transcript_codec", "pack_fit")
pub fn pack_fit(note: String, source: String, image: types.Image) -> BitArray

/// Decode an image fit row with its image's reader attached. Any other row
/// is an error.
@external(erlang, "albedo_transcript_codec", "unpack_fit")
pub fn unpack_fit(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(transcript.ImageFit, Nil)

/// Decode a packed row. `read` fetches a stored image payload by hash when
/// the image is consumed. An image fit row reads as its note.
@external(erlang, "albedo_transcript_codec", "unpack")
pub fn unpack(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(types.Input, Nil)

/// Pack a list of inputs, each packed like a transcript row.
@external(erlang, "albedo_transcript_codec", "pack_list")
pub fn pack_list(inputs: List(types.Input)) -> BitArray

/// Decode a packed list, failing the whole list on any malformed item.
@external(erlang, "albedo_transcript_codec", "unpack_list")
pub fn unpack_list(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(List(types.Input), Nil)
