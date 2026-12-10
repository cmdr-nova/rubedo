//// A persistent-agent merge reads one level below the memories it joins:
//// the rows written memories were formed from, or the memories a level of
//// consolidated ones was made from, and the memories themselves only when
//// that lower level is mixed or would not fit one summarizer request.

import albedo/composition/extensions
import albedo/history/conversation
import albedo/runtime
import albedo/session/family as core_family
import albedo_ext_lcm/memory
import albedo_ext_persistent_agent
import albedo_lcm/graph
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const session = "persistent-test"

/// Past the default `memoryTokens`, so four of them consolidate.
fn big(label: String) -> String {
  label <> " " <> string.repeat("memory ", 12_000)
}

/// Commits `exchanges` user and assistant rows, lets `build` save the
/// graph over them, compacts, and answers each request the merges sent.
fn merges(
  exchanges: Int,
  said: fn(Int) -> String,
  build: fn(storage.Storage, List(transcript.SourcedEntry)) -> Nil,
) -> List(compaction.SummaryRequest) {
  // Only settled sizes start a consolidation: teach the route the provider
  // counts what the crude measure does.
  let request =
    types.Request(
      "model",
      Some(""),
      [types.User("abcd")],
      [],
      None,
      types.defaults,
    )
  list.each([1, 2, 3], fn(_) {
    size.observe(size.Route("", "model", size.by_bytes), 13, request)
  })
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(
        [memory.extension(), albedo_ext_persistent_agent.extension()],
        [
          "lcm-memory",
          "persistent-agent",
        ],
      ),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session,
        "new session",
        "/tmp",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let assert Ok(opened) = runtime.open_session(host, session, "/tmp")
  let history =
    list.flat_map(upto(exchanges), fn(n) {
      [types.User(said(n)), types.Assistant("answer " <> int.to_string(n))]
    })
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      session,
      history,
      session_info.Idle,
      Some("provider"),
    )
  let assert Ok(rows) = conversation.load_sources(ledger, session)
  build(storage.new(ledger, "lcm-memory", graph.tables), rows)
  let asked = process.new_subject()
  let assert Ok(_) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(opened),
      "model",
      "model",
      "",
      fn(request) {
        process.send(asked, request)
        Ok(compaction.Summary("merged", False, None))
      },
      history,
    )
  runtime.stop(host)
  drain(asked, [])
}

/// 1 through `n`.
fn upto(n: Int) -> List(Int) {
  int.range(n, 0, [], list.prepend)
}

fn drain(
  asked: process.Subject(compaction.SummaryRequest),
  seen: List(compaction.SummaryRequest),
) -> List(compaction.SummaryRequest) {
  case process.receive(asked, 0) {
    Ok(request) -> drain(asked, [request, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// A written memory of each exchange's two rows, its text `big` and labelled.
fn leaves(
  handle: storage.Storage,
  rows: List(transcript.SourcedEntry),
  label: fn(Int) -> String,
) -> List(graph.Node) {
  let leaves =
    list.sized_chunk(rows, 2)
    |> list.index_map(fn(pair, index) {
      let assert [first, last] = pair
      graph.Leaf(
        first.source.seq,
        last.source.seq,
        label(index + 1),
        False,
        None,
      )
    })
  let assert Ok(_) =
    graph.save_leaves_as(handle, session, leaves, graph.memory_voice)
  let assert Ok(frontier) = graph.frontier(handle, session)
  frontier
}

fn text(request: compaction.SummaryRequest) -> String {
  list.map(request.evicted, fn(input) {
    case input {
      types.User(value) | types.Assistant(value) -> value
      _ -> ""
    }
  })
  |> string.join("\n")
}

pub fn written_memories_merge_from_their_rows_test() -> Nil {
  let assert [request] =
    merges(4, fn(n) { "said " <> int.to_string(n) }, fn(handle, rows) {
      leaves(handle, rows, fn(n) { big("leaf " <> int.to_string(n)) })
      Nil
    })
  assert string.starts_with(
    request.instructions,
    "This is the conversation itself",
  )
  assert string.contains(text(request), "said 1")
  assert string.contains(text(request), "said 4")
  assert !string.contains(text(request), "leaf 1")
}

pub fn consolidated_memories_merge_from_the_memories_below_test() -> Nil {
  let assert [request] =
    merges(16, fn(n) { "said " <> int.to_string(n) }, fn(handle, rows) {
      leaves(handle, rows, fn(n) { "leaf " <> int.to_string(n) })
      |> list.sized_chunk(4)
      |> list.index_map(fn(children, index) {
        let assert Ok(_) =
          graph.save_parent_as(
            handle,
            session,
            children,
            big("parent " <> int.to_string(index + 1)),
            False,
            None,
            graph.memory_voice,
          )
      })
      Nil
    })
  assert string.starts_with(
    request.instructions,
    "These are your own earlier, more detailed memories",
  )
  // Every child in order, each after the note naming it, and none of the
  // memories it replaces.
  let remembered =
    list.map(request.evicted, fn(input) {
      let assert types.User(value) = input
      let assert Ok(#(_, memory)) = string.split_once(value, "\n")
      memory
    })
  assert remembered == list.map(upto(16), fn(n) { "leaf " <> int.to_string(n) })
}

pub fn a_mixed_batch_merges_its_own_memories_test() -> Nil {
  let assert [request] =
    merges(5, fn(n) { "said " <> int.to_string(n) }, fn(handle, rows) {
      let assert [_, ..rest] =
        leaves(handle, rows, fn(n) { big(big("leaf " <> int.to_string(n))) })
      let assert Ok(_) =
        graph.save_parent_as(
          handle,
          session,
          rest,
          big(big("parent")),
          False,
          None,
          graph.memory_voice,
        )
      Nil
    })
  assert string.starts_with(request.instructions, "These are your own memories")
  assert string.contains(text(request), "leaf 1")
  assert string.contains(text(request), "parent")
  assert !string.contains(text(request), "said 1")
}

pub fn rows_past_one_request_merge_the_memories_themselves_test() -> Nil {
  let assert [request] =
    merges(
      4,
      fn(n) { int.to_string(n) <> string.repeat(" said", 100_000) },
      fn(handle, rows) {
        leaves(handle, rows, fn(n) { big("leaf " <> int.to_string(n)) })
        Nil
      },
    )
  assert string.starts_with(request.instructions, "These are your own memories")
  assert string.contains(text(request), "leaf 4")
}
