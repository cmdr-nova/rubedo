//// The journal commits first and can outlive the tool result. Once the
//// transcript has the same output, the journal keeps its own status, value
//// and timing and reads just the output from that row. A rewrite or rewind
//// detaches the original bytes before replacing the row.

import albedo/generated/sql/kernel/cell_storage_sql as sql
import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo/platform/host/rewrite_page
import albedo_bytes/digest
import albedo_model as types
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// Link new tool results after settlement assigns their final positions.
pub fn share_committed(
  db: sqlight.Connection,
  entries: List(transcript.Entry),
) -> Result(Nil, String) {
  list.try_each(entries, fn(entry) {
    case entry.source, entry.input {
      Some(transcript.SourceRef(session, seq)), types.ToolOutput(_, text, []) ->
        share(db, session, seq, text)
      _, _ -> Ok(Nil)
    }
  })
}

/// A report may have been filtered, or the cell may have finished in the
/// background after its reply. In either case retain the journal's bytes.
fn share(
  db: sqlight.Connection,
  session: String,
  seq: Int,
  text: String,
) -> Result(Nil, String) {
  case long_output(text) {
    Error(Nil) -> Ok(Nil)
    Ok(#(id, output)) -> {
      use rows <- result.try(sql.inline_outcome(db:, id:, session:))
      case list.filter_map(rows, reduced(_, id, output)) {
        [#(payload, hash)] ->
          sql.share_output(
            db:,
            id:,
            session:,
            seq: Some(seq),
            payload: Some(payload),
            hash: Some(hash),
          )
        _ -> Ok(Nil)
      }
    }
  }
}

/// A saved tool result that names the cell it reports.
pub opaque type Report {
  Report(session: String, seq: Int, row: BitArray, id: String, output: String)
}

/// The cell result the transcript row `row` holds, when it is long enough to
/// be worth sharing.
pub fn reported(
  session: String,
  seq: Int,
  row: BitArray,
) -> Result(Report, Nil) {
  use text <- result.try(stored_output(row))
  use #(id, output) <- result.map(long_output(text))
  Report(session, seq, row, id, output)
}

/// Each of `reports` whose cell still has its own copy of the output, with
/// that saved outcome.
pub fn unshared(
  db: sqlight.Connection,
  reports: List(Report),
) -> Result(List(#(Report, BitArray)), String) {
  let wanted =
    json.array(reports, fn(report) {
      json.array([report.id, report.session], json.string)
    })
    |> json.to_string
  use rows <- result.map(sql.inline_outcomes(db:, wanted:))
  let found =
    list.map(rows, fn(row) { #(row.position, row.payload) }) |> dict.from_list
  list.index_map(reports, fn(report, position) {
    use outcome <- result.map(dict.get(found, position))
    #(report, outcome)
  })
  |> result.values
}

pub opaque type Link {
  Link(report: Report, outcome: BitArray, payload: BitArray, hash: BitArray)
}

/// The link to make when both copies hold the same output.
pub fn matched(copy: #(Report, BitArray)) -> Result(Link, Nil) {
  let #(report, outcome) = copy
  use #(payload, hash) <- result.map(reduced(outcome, report.id, report.output))
  Link(report, outcome, payload, hash)
}

/// Saves `links`, except one whose cell or transcript row changed since it
/// was matched, and answers the bytes the journal no longer holds.
pub fn link(db: sqlight.Connection, links: List(Link)) -> Result(Int, String) {
  use <- bool.guard(links == [], Ok(0))
  let joined = fn(value) { rewrite_page.joined(list.map(links, value)) }
  let #(packed, new) = joined(fn(link: Link) { link.payload })
  let #(hashes, hash) = joined(fn(link) { link.hash })
  let #(read, old) = joined(fn(link) { link.outcome })
  let #(bodies, body) = joined(fn(link) { link.report.row })
  let places =
    list.zip(list.zip(new, hash), list.zip(old, body))
    |> list.map(fn(place) {
      let #(#(new, hash), #(old, body)) = place
      list.flat_map([new, hash, old, body], fn(at) { [at.0, at.1] })
    })
  sql.link_outputs(
    db:,
    packed:,
    hashes:,
    read:,
    bodies:,
    links: list.zip(links, places)
      |> json.array(fn(entry) {
        let #(link, places) = entry
        json.preprocessed_array([
          json.string(link.report.id),
          json.string(link.report.session),
          json.int(link.report.seq),
          ..list.map(places, json.int)
        ])
      })
      |> json.to_string,
  )
  |> result.replace(bit_array.byte_size(read) - bit_array.byte_size(packed))
}

/// The journal's outcome without its output, and that output's hash, when the
/// outcome is cell `id`'s and holds exactly `output`.
fn reduced(
  bytes: BitArray,
  id: String,
  output: String,
) -> Result(#(BitArray, BitArray), Nil) {
  case cell_codec.unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(Ok(outcome))
      if outcome.id == id && outcome.images == [] && outcome.output == output
    ->
      Ok(#(
        cell_codec.pack(Ok(python.Outcome(..outcome, output: ""))),
        digest.sha256(<<output:utf8>>),
      ))
    _ -> Error(Nil)
  }
}

fn long_output(text: String) -> Result(#(String, String), Nil) {
  use <- bool.guard(string.code_unit_size(text) < 512, Error(Nil))
  use #(id, output) <- result.try(fields(text))
  case string.code_unit_size(output) < 512 {
    True -> Error(Nil)
    False -> Ok(#(id, output))
  }
}

fn fields(text: String) -> Result(#(String, String), Nil) {
  let decoder = {
    use id <- decode.field("cell_id", decode.string)
    use output <- decode.field("output", decode.string)
    decode.success(#(id, output))
  }
  json.parse(text, decoder) |> result.replace_error(Nil)
}

/// Reject a missing or misdirected reference rather than returning empty output.
pub fn restore(
  saved: Result(python.Outcome, python.Error),
  hash: Option(BitArray),
  row: Option(BitArray),
) -> Result(Result(python.Outcome, python.Error), String) {
  case saved, hash, row {
    _, None, None -> Ok(saved)
    Ok(outcome), Some(expected), Some(bytes) if outcome.output == "" -> {
      use text <- result.try(
        stored_output(bytes) |> result.replace_error(invalid),
      )
      use #(id, output) <- result.try(
        fields(text) |> result.replace_error(invalid),
      )
      case id == outcome.id && digest.sha256(<<output:utf8>>) == expected {
        True -> Ok(Ok(python.Outcome(..outcome, output:)))
        False -> Error(invalid)
      }
    }
    _, _, _ -> Error(invalid)
  }
}

const invalid = "invalid shared cell output"

fn stored_output(bytes: BitArray) -> Result(String, Nil) {
  case transcript_codec.unpack(bytes, fn(_) { Error(Nil) }) {
    Ok(types.ToolOutput(_, text, [])) -> Ok(text)
    _ -> Error(Nil)
  }
}
