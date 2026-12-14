//// The responses the Responses route answered with `store`, kept so a later
//// request that names one as `previous_response_id` sends only its new
//// input. A row holds what one request added and what its reply said,
//// linked to the response before it, so reading a chain walks the links
//// instead of every row copying the conversation.

import albedo_bytes/term_codec
import albedo_ext_proxy/generated/sql/chains_sql
import albedo_model as types
import albedo_sdk/storage
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The tables the chains keep.
pub const tables = ["proxy_responses"]

/// A response unused this long is deleted the next time one is saved: 30
/// days. Continuing a chain uses every response in it.
const kept_seconds = 2_592_000

/// Continuing refreshes a response's last use at most this often, so a long
/// chain is not rewritten on every request.
const touch_seconds = 86_400

/// One kept response.
pub type Response {
  Response(
    id: String,
    previous: Option(String),
    /// The profile that answered; its native output replays only to it.
    profile: String,
    /// The leading system and developer messages of a chain's first input,
    /// which every later request of the chain reads as instructions.
    system: Option(String),
    /// What a provider's kept conversation depends on (`fingerprint`).
    fingerprint: String,
    /// The provider's id for this reply when the provider kept the
    /// conversation, so the next request can continue there.
    thread: Option(String),
    /// What this request added, portable to every profile.
    input: List(types.Input),
    /// The reply's native output.
    output: List(types.ReplayItem),
  )
}

/// Why a chain cannot be continued.
pub type Missing {
  /// No kept response answers the id: it was never stored, went unused for
  /// 30 days, or an earlier response of its chain did.
  NotFound(id: String)
  /// A kept response did not read back.
  Damaged(id: String)
  /// The store could not be read.
  Unavailable(reason: String)
}

pub fn describe(missing: Missing) -> String {
  case missing {
    NotFound(id) -> "Previous response with id '" <> id <> "' not found."
    Damaged(id) -> "Previous response with id '" <> id <> "' did not read back."
    Unavailable(reason) -> "kept responses are unavailable: " <> reason
  }
}

/// Keeps `response`, and deletes the responses unused for `kept_seconds`.
pub fn save(
  storage: storage.Storage,
  response: Response,
  now: Int,
) -> Result(Nil, String) {
  let input = pack(list.map(response.input, transcript_codec.pack))
  let output =
    pack(
      list.map(response.output, fn(item) {
        transcript_codec.pack(types.Replay(item))
      }),
    )
  storage.writing(storage, fn(db) {
    use <- storage.transaction(db)
    use _ <- result.try(chains_sql.delete_unused(
      db:,
      cutoff: now - kept_seconds,
    ))
    chains_sql.insert_response(
      db:,
      id: response.id,
      previous: response.previous,
      profile: response.profile,
      system: response.system,
      fingerprint: response.fingerprint,
      thread: response.thread,
      input:,
      output:,
      now:,
    )
  })
}

/// The chain ending at `id`, oldest first, marking every response in it used.
/// A response unused for `kept_seconds` ends the chain whether or not a save
/// has deleted it yet, so reading never brings it back.
pub fn chain(
  storage: storage.Storage,
  id: String,
  now: Int,
) -> Result(List(Response), Missing) {
  storage.writing(storage, fn(db) {
    use <- storage.transaction(db)
    use rows <- result.try(chains_sql.chain_ending(
      db:,
      id:,
      cutoff: now - kept_seconds,
    ))
    case rows {
      // The first row must start the chain: a row that names a previous one
      // the store no longer has, or no longer keeps, lost its earlier turns.
      [] | [chains_sql.ChainRow(previous: Some(_), ..), ..] -> Ok(None)
      rows -> {
        let ids =
          json.array(rows, fn(row) { json.string(row.id) }) |> json.to_string
        chains_sql.touch_responses(db:, now:, ids:, stale: now - touch_seconds)
        |> result.replace(Some(rows))
      }
    }
  })
  |> result.map_error(Unavailable)
  |> result.try(fn(found) {
    case found {
      None -> Error(NotFound(id))
      Some(rows) -> list.try_map(rows, read)
    }
  })
}

/// The conversation a chain holds, as history: each request's input, then
/// its reply's output tagged with the profile that produced it.
pub fn history(chain: List(Response)) -> List(transcript.Entry) {
  list.flat_map(chain, fn(response) {
    list.append(
      list.map(response.input, entry(_, None)),
      list.map(response.output, fn(item) {
        entry(types.Replay(item), Some(response.profile))
      }),
    )
  })
}

fn entry(input: types.Input, provider: Option(String)) -> transcript.Entry {
  transcript.Entry(input, None, provider, None, None, None, False)
}

/// The row `response` is kept as: its input and output as packed
/// transcript rows, each list compressed.
pub fn row(response: Response) -> chains_sql.ChainRow {
  chains_sql.ChainRow(
    response.id,
    response.previous,
    response.profile,
    response.system,
    response.fingerprint,
    response.thread,
    pack(list.map(response.input, transcript_codec.pack)),
    pack(
      list.map(response.output, fn(item) {
        transcript_codec.pack(types.Replay(item))
      }),
    ),
  )
}

/// The response a kept row holds.
pub fn read(row: chains_sql.ChainRow) -> Result(Response, Missing) {
  let read = fn(_) { Error(Nil) }
  let unpacked = {
    use input <- result.try(unpack(row.input))
    use input <- result.try(
      list.try_map(input, transcript_codec.unpack(_, read)),
    )
    use output <- result.try(unpack(row.output))
    use output <- result.map(
      list.try_map(output, fn(bytes) {
        case transcript_codec.unpack(bytes, read) {
          Ok(types.Replay(item)) -> Ok(item)
          _ -> Error(Nil)
        }
      }),
    )
    Response(
      row.id,
      row.previous,
      row.profile,
      row.system,
      row.fingerprint,
      row.thread,
      input,
      output,
    )
  }
  result.replace_error(unpacked, Damaged(row.id))
}

/// Transcript rows, packed as one compressed list.
fn pack(rows: List(BitArray)) -> BitArray {
  term_codec.encode_compressed(rows, 6)
}

fn unpack(bytes: BitArray) -> Result(List(BitArray), Nil) {
  use term <- result.try(term_codec.decode_safe(bytes))
  decode.run(term, decode.list(decode.bit_array)) |> result.replace_error(Nil)
}
