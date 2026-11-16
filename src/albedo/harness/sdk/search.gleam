//// Finding transcript rows by their text: the one search behind
//// transcript_grep, lcm_grep, `h.search_messages`, and `agents.sessions`.
////
//// SQLite narrows the stored rows to candidates one window of rows at a
//// time, so no search holds the store for long, and only candidates are
//// decoded. A candidate's text, as retrieval tools show it, then decides,
//// case-insensitively.

import albedo/harness/compaction
import albedo/harness/sdk/history
import albedo/harness/sdk/storage
import albedo/harness/sdk/tool
import albedo/text_scalars
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import sqlight

/// A row whose text contains the needle.
pub type Match {
  Match(seq: Int, text: String)
}

/// `pattern` trimmed, checked, and lowercased for matching.
pub fn needle(pattern: String) -> Result(String, String) {
  let pattern = string.trim(pattern)
  case pattern != "" && text_scalars.length(pattern) <= 200 {
    True -> Ok(string.lowercase(pattern))
    False -> Error("search pattern must be 1..200 characters")
  }
}

/// Up to `count` of `session`'s rows whose text contains `needle`, newest
/// first. Paging stops once it has them.
pub fn newest(
  ledger: storage.Storage,
  session: String,
  needle: String,
  count: Int,
) -> Result(List(Match), String) {
  use _ <- result.try(permitted(ledger, "newest", session))
  use #(low, high) <- result.try(bounds(ledger, session))
  let scan =
    Scan(
      ledger,
      needle,
      probe(needle),
      session,
      low,
      high,
      False,
      fn(found) { list.length(found) < count },
      fn(found, match) { [match, ..found] },
    )
  pages(scan, high + 1, [])
  |> result.map(list.reverse)
}

/// The sessions that may hold a row whose text contains `needle`: those
/// with a row whose indexed text holds each of its trigrams, or a row the
/// index has not read yet. None when `needle` is shorter than a trigram,
/// which the index cannot look up, or when more than `candidate_rows` rows
/// may hold it, since walking the sessions fills a page sooner than
/// gathering that many.
pub fn candidates(
  ledger: storage.Storage,
  needle: String,
) -> Result(Option(Set(String)), String) {
  use _ <- result.try(storage.permit(
    ledger,
    "albedo/harness/sdk/search",
    "candidates",
  ))
  case list.unique(trigrams(string.to_utf_codepoints(needle))) {
    [] -> Ok(None)
    trigrams -> {
      let query =
        list.map(trigrams, fn(trigram) {
          "\"" <> string.replace(trigram, "\"", "\"\"") <> "\""
        })
        |> string.join(" AND ")
      use count <- result.try(storage.read(
        ledger,
        "SELECT COUNT(*) FROM (" <> candidate_rows_sql <> " LIMIT ?)",
        [sqlight.text(query), sqlight.int(candidate_rows + 1)],
        decode.field(0, decode.int, decode.success),
      ))
      case count {
        [count] if count <= candidate_rows ->
          storage.read(
            ledger,
            // The session index is smaller than the rows it would otherwise
            // look up one by one.
            "SELECT DISTINCT session FROM transcript INDEXED BY transcript_session WHERE seq IN ("
              <> candidate_rows_sql
              <> ")",
            [sqlight.text(query)],
            decode.field(0, decode.string, decode.success),
          )
          |> result.map(fn(sessions) { Some(set.from_list(sessions)) })
        _ -> Ok(None)
      }
    }
  }
}

const candidate_rows = 50_000

const candidate_rows_sql =
  "SELECT rowid FROM transcript_text WHERE transcript_text MATCH ? UNION ALL SELECT seq FROM transcript_text_pending"

/// Each run of three code points in `points`, as the trigram tokenizer
/// splits text.
fn trigrams(points: List(UtfCodepoint)) -> List(String) {
  case points {
    [first, ..rest] ->
      case rest {
        [second, third, ..] -> [
          string.from_utf_codepoints([first, second, third]),
          ..trigrams(rest)
        ]
        _ -> []
      }
    [] -> []
  }
}

type Scan(a) {
  Scan(
    ledger: storage.Storage,
    needle: String,
    probe: String,
    session: String,
    low: Int,
    high: Int,
    ascending: Bool,
    wants: fn(a) -> Bool,
    step: fn(a, Match) -> a,
  )
}

const window_rows = 2048

fn bounds(
  ledger: storage.Storage,
  session: String,
) -> Result(#(Int, Int), String) {
  use rows <- result.try(
    storage.read(
      ledger,
      "SELECT (SELECT COALESCE(MIN(seq),1) FROM transcript WHERE session=?),(SELECT COALESCE(MAX(seq),0) FROM transcript WHERE session=?)",
      [sqlight.text(session), sqlight.text(session)],
      {
        use low <- decode.field(0, decode.int)
        use high <- decode.field(1, decode.int)
        decode.success(#(low, high))
      },
    ),
  )
  case rows {
    [bounds] -> Ok(bounds)
    _ -> Error("could not read transcript bounds")
  }
}

/// Page the session's rows before filtering candidates, so a rare probe
/// cannot make one store call scan the whole transcript. The cursor advances
/// even when no row in the page contains the probe. A page selects seqs
/// alone, and payloads are read only for rows the probe picks. Paging stops
/// at the scan's bound or once it wants no more matches.
fn pages(scan: Scan(a), cursor: Int, acc: a) -> Result(a, String) {
  let #(comparison, order, boundary) = case scan.ascending {
    True -> #(">", "ASC", "MAX")
    False -> #("<", "DESC", "MIN")
  }
  use rows <- result.try(
    storage.read(
      scan.ledger,
      "WITH page AS MATERIALIZED (SELECT seq FROM transcript WHERE session=? AND seq>=? AND seq<=? AND seq"
        <> comparison
        <> "? ORDER BY seq "
        <> order
        <> " LIMIT ?), hits AS (SELECT seq,payload FROM transcript WHERE seq IN page AND instr(lower(payload),?)>0) SELECT (SELECT COALESCE("
        <> boundary
        <> "(seq),-1) FROM page),hits.seq,hits.payload FROM (SELECT 1) LEFT JOIN hits ON 1 ORDER BY hits.seq "
        <> order,
      [
        sqlight.text(scan.session),
        sqlight.int(scan.low),
        sqlight.int(scan.high),
        sqlight.int(cursor),
        sqlight.int(window_rows),
        sqlight.text(scan.probe),
      ],
      {
        use cursor <- decode.field(0, decode.int)
        use seq <- decode.field(1, decode.optional(decode.int))
        use payload <- decode.field(2, decode.optional(decode.bit_array))
        decode.success(
          #(cursor, case seq, payload {
            Some(seq), Some(payload) -> Some(#(seq, payload))
            _, _ -> None
          }),
        )
      },
    ),
  )
  case rows {
    [#(-1, _)] -> Ok(acc)
    [#(next, _), ..] -> {
      let acc =
        list.fold(rows, acc, fn(acc, row) {
          case row.1 {
            Some(candidate) -> visit(scan, acc, candidate)
            None -> acc
          }
        })
      let last = case scan.ascending {
        True -> next >= scan.high
        False -> next <= scan.low
      }
      case last || !scan.wants(acc) {
        True -> Ok(acc)
        False -> pages(scan, next, acc)
      }
    }
    [] -> Error("could not read transcript search page")
  }
}

pub type Page {
  Page(count: Int, matches: List(Match))
}

/// Count every confirmed match while retaining only the chronological page.
/// Exact counts still require scanning every candidate inside the range.
pub fn page(
  ledger: storage.Storage,
  session: String,
  needle: String,
  first: Int,
  last: Int,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use _ <- result.try(permitted(ledger, "page", session))
  page_without(ledger, session, needle, first, last, offset, limit, None)
}

/// `page` that leaves row `skip` out of the matches and the count.
pub fn page_without(
  ledger: storage.Storage,
  session: String,
  needle: String,
  first: Int,
  last: Int,
  offset: Int,
  limit: Int,
  skip: Option(Int),
) -> Result(Page, String) {
  use _ <- result.try(permitted(ledger, "page_without", session))
  use snapshot <- result.try(history.snapshot(ledger, session))
  let scan =
    Scan(
      ledger,
      needle,
      probe(needle),
      session,
      first,
      int.min(last, snapshot.upper),
      True,
      fn(_) { True },
      fn(page: Page, match) {
        use <- bool.guard(skip == Some(match.seq), page)
        let matches = case page.count >= offset && page.count - offset < limit {
          True -> [match, ..page.matches]
          False -> page.matches
        }
        Page(page.count + 1, matches)
      },
    )
  pages(scan, first - 1, Page(0, []))
  |> result.map(fn(page) { Page(page.count, list.reverse(page.matches)) })
}

/// The seq of the row that issues the call `session` is running now: its
/// newest assistant row, if that one holds calls. A running call's row is
/// committed before the call runs and only results follow it, so a search the
/// session runs on itself would otherwise find the call that runs it.
pub fn running_call(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(Int), String) {
  use _ <- result.try(permitted(ledger, "running_call", session))
  use rows <- result.try(
    storage.read(
      ledger,
      "SELECT seq,payload FROM transcript WHERE session=? ORDER BY seq DESC LIMIT 32",
      [sqlight.text(session)],
      {
        use seq <- decode.field(0, decode.int)
        use payload <- decode.field(1, decode.bit_array)
        decode.success(#(seq, payload))
      },
    ),
  )
  let assistant =
    list.find_map(rows, fn(row) {
      let text =
        history.read_input(ledger, row.1)
        |> result.map(tool.row_text)
        |> result.unwrap("")
      case string.starts_with(text, "[assistant]\n") {
        True -> Ok(#(row.0, string.contains(text, "\n[call ")))
        False -> Error(Nil)
      }
    })
  case assistant {
    Ok(#(seq, True)) -> Ok(Some(seq))
    _ -> Ok(None)
  }
}

/// `acc` stepped with `row` while the scan wants matches and its text holds
/// the needle. Packed rows also match on field names and tags, so the text
/// decides.
fn visit(scan: Scan(a), acc: a, row: #(Int, BitArray)) -> a {
  let #(seq, payload) = row
  use <- bool.guard(!scan.wants(acc), acc)
  let text =
    history.read_input(scan.ledger, payload)
    |> result.map(tool.row_text)
    |> result.unwrap("")
  case string.contains(string.lowercase(text), scan.needle) {
    True -> scan.step(acc, Match(seq, text))
    False -> acc
  }
}

/// The longest ASCII stretch of `needle` that a stored row holds as it is
/// written: every row that contains the needle contains it, and SQLite folds
/// its case. A provider's JSON escapes quotes, backslashes and control
/// characters, so those end a stretch. "" (every row) when there is none.
fn probe(needle: String) -> String {
  let #(longest, _) =
    list.fold(string.to_graphemes(needle), #("", ""), fn(runs, grapheme) {
      let #(longest, current) = runs
      case string.byte_size(grapheme) == 1 && !escaped_in_json(grapheme) {
        False -> #(longest, "")
        True -> {
          let current = current <> grapheme
          case text_scalars.length(current) > text_scalars.length(longest) {
            True -> #(current, current)
            False -> #(longest, current)
          }
        }
      }
    })
  longest
}

fn escaped_in_json(grapheme: String) -> Bool {
  case string.to_utf_codepoints(grapheme) {
    [codepoint] -> {
      let code = string.utf_codepoint_to_int(codepoint)
      code < 32 || grapheme == "\"" || grapheme == "\\"
    }
    _ -> False
  }
}

/// The label of a rendered row: `user`, `assistant`, or `tool`.
pub fn kind(text: String) -> String {
  case text {
    "[" <> rest ->
      case string.split_once(rest, "]") {
        Ok(#(label, _)) ->
          case string.split_once(label, " ") {
            Ok(#(word, _)) -> word
            Error(_) -> label
          }
        Error(_) -> ""
      }
    _ -> ""
  }
}

/// Up to 400 graphemes of `text` from a little before the first place it
/// contains `needle`, case-insensitively.
pub fn preview(text: String, needle: String) -> String {
  let at = case string.split_once(string.lowercase(text), needle) {
    Ok(#(before, _)) -> text_scalars.length(before)
    Error(_) -> 0
  }
  case at > 120 {
    True -> "…" <> tool.excerpt(text_scalars.drop(text, at - 100), 400)
    False -> tool.excerpt(text, 400)
  }
}

/// The rows of `session`'s durable transcript whose text contains `pattern`,
/// case-insensitively: a page of at most 20 seqs with their kind and a
/// preview, oldest first, among the rows after `after` and before `before`.
/// A search of the session's own transcript (`own`) leaves out the call that
/// runs it.
pub fn transcript_grep(
  ledger: storage.Storage,
  session: String,
  pattern: String,
  limit: Int,
  offset: Int,
  after: Option(Int),
  before: Option(Int),
  own: Bool,
) -> Result(json.Json, String) {
  use _ <- result.try(permitted(ledger, "transcript_grep", session))
  use needle <- result.try(needle(pattern))
  use _ <- result.try(compaction.require(
    offset >= 0,
    "transcript search offset must be nonnegative",
  ))
  let limit = int.clamp(limit, 1, 20)
  use skip <- result.try(case own {
    True -> running_call(ledger, session)
    False -> Ok(None)
  })
  use page <- result.try(page_without(
    ledger,
    session,
    needle,
    option.map(after, fn(seq) { seq + 1 }) |> option.unwrap(0),
    option.map(before, fn(seq) { seq - 1 })
      |> option.unwrap(9_223_372_036_854_775_807),
    offset,
    limit,
    skip,
  ))
  let next = offset + limit
  Ok(
    json.object([
      #("pattern", json.string(string.trim(pattern))),
      #("offset", json.int(offset)),
      #("count", json.int(page.count)),
      #("next_offset", tool.next_offset(next, next < page.count)),
      #(
        "rows",
        json.array(page.matches, fn(match) {
          json.object([
            #("seq", json.int(match.seq)),
            #("kind", json.string(kind(match.text))),
            #("preview", json.string(preview(match.text, needle))),
          ])
        }),
      ),
    ]),
  )
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(ledger, "albedo/harness/sdk/search", function, session)
}
