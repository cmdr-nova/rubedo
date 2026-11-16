//// A summarizer reply that stopped early must never be kept as a summary:
//// a refusal or a filter keeps nothing, and so does an output limit reached
//// while the reply was still short, which is how a reply ends when its
//// thinking spent the budget. Each provider maps its own stop reasons onto
//// `types.Finish`, and the fake E2E provider can produce only a few of them,
//// so this covers every finish against the one rule they all reach.

import albedo/harness/compaction
import albedo/openai_api/types
import gleam/string
import gleeunit/should

pub fn a_finished_reply_is_kept_trimmed_test() -> Nil {
  compaction.reply_text("  remembered  ", types.Complete)
  |> should.equal(Ok(compaction.Summary("remembered", False)))
  compaction.reply_text("remembered", types.ToolCalls)
  |> should.equal(Ok(compaction.Summary("remembered", False)))
}

pub fn an_empty_reply_is_empty_whatever_stopped_it_test() -> Nil {
  compaction.reply_text(" ", types.Complete)
  |> should.equal(Error(compaction.empty_summary))
  compaction.reply_text("", types.OtherFinish("refusal"))
  |> should.equal(Error(compaction.empty_summary))
}

pub fn a_refused_or_filtered_reply_keeps_nothing_test() -> Nil {
  let assert Error(refused) =
    compaction.reply_text(
      "# Session memory\n\nThe user is ana (DM channel `1560837207336689",
      types.OtherFinish("refusal"),
    )
  compaction.unfinished_summary(refused) |> should.be_true
  let assert Error(filtered) =
    compaction.reply_text("partial", types.ContentFiltered)
  compaction.unfinished_summary(filtered) |> should.be_true
}

pub fn a_short_reply_cut_at_its_limit_keeps_nothing_test() -> Nil {
  let assert Error(reason) =
    compaction.reply_text("a title and half a line", types.LengthLimit)
  compaction.unfinished_summary(reason) |> should.be_true
}

pub fn a_long_reply_cut_at_its_limit_says_where_it_stopped_test() -> Nil {
  let long = string.repeat("remembered ", 400)
  let assert Ok(kept) = compaction.reply_text(long, types.LengthLimit)
  string.starts_with(kept.text, "remembered") |> should.be_true
  should.be_true(string.length(kept.text) > string.length(string.trim(long)))
  kept.cut_off |> should.be_true
  let assert Ok(finished) = compaction.reply_text(long, types.Complete)
  finished.cut_off |> should.be_false
  // The flag is the fact: a finished reply that happens to end with the
  // mark's words is not cut off.
  let assert Ok(lookalike) = compaction.reply_text(kept.text, types.Complete)
  lookalike.cut_off |> should.be_false
}

pub fn other_errors_are_not_recoverable_test() -> Nil {
  compaction.unfinished_summary("summarizer provider request failed: 500")
  |> should.be_false
}
