//// Unit checks for `albedo_lcm.source_text` (including `Replay` tool calls)
//// and `albedo_lcm/graph`'s single-connection `saved_in` and guarded
//// `forget_session`. Full store-and-transcript integration stays in `apps/albedo`.

import albedo_lcm
import albedo_lcm/generated/sql/graph_sql
import albedo_lcm/graph
import albedo_model as types
import albedo_sdk/core_tables
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic
import gleam/option.{None, Some}
import gleeunit
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

fn stub_store() -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: fn(_, _) { Error("unused") },
        summaries: fn(_, _) { Error("unused") },
        find: fn(_, _) { Error("unused") },
        all: fn(_) { Error("unused") },
        occupied: fn(_, _) { Error("unused") },
        standing: fn(_, _) { Error("unused") },
        importing: fn(_, _) { Error("unused") },
        info: fn(_, _) { Error("unused") },
        listing: fn(_, _, _, _) { Error("unused") },
        acp_marker: fn(_, _) { Error("unused") },
        context_use: fn(_, _) { Error("unused") },
        prompts_metadata: fn(_, _) { Error("unused") },
        prompt_snapshot: fn(_, _) { Error("unused") },
        assistant_name: fn(_, _) { Error("unused") },
        agent_snapshots: fn(_, _) { Error("unused") },
        counts_by_cwd: fn(_, _) { Error("unused") },
        in_origins: fn(_, _) { Error("unused") },
      ),
      family: core_tables.Family(
        member: fn(_, _) { Error("unused") },
        children: fn(_, _) { Error("unused") },
        named: fn(_, _, _) { Error("unused") },
        address: fn(_, _) { Error("unused") },
        remote: fn(_, _, _) { Error("unused") },
        started_by: fn(_, _) { Error("unused") },
        role: fn(_, _) { Error("unused") },
        set_role: fn(_, _, _) { Error("unused") },
        verifier: fn(_, _) { Error("unused") },
        set_verifier: fn(_, _, _) { Error("unused") },
        peer_closed: fn(_, _) { Error("unused") },
      ),
      transcript: core_tables.Transcript(
        snapshot: fn(_, _) { Error("unused") },
        source_stats: fn(_, _, _) { Error("unused") },
        latest_user_seq: fn(_, _, _, _) { Error("unused") },
        rows_before: fn(_, _, _) { Error("unused") },
        seqs: fn(_, _, _, _) { Error("unused") },
        span: fn(_, _, _) { Error("unused") },
        image_fits: fn(_, _, _, _) { Error("unused") },
        sources: fn(_, _, _, _, _) { Error("unused") },
        conversation_page: fn(_, _, _, _) { Error("unused") },
        user_payload: fn(_, _, _) { Error("unused") },
        uploads: fn(_, _, _, _) { Error("unused") },
        newest: fn(_, _, _) { Error("unused") },
        bounds: fn(_, _) { Error("unused") },
        window: fn(_, _) { Error("unused") },
        candidates: fn(_, _, _) { Error("unused") },
      ),
      mail: core_tables.Mail(
        statuses: fn(_, _) { Error("unused") },
        queued: fn(_, _) { Error("unused") },
        filed: fn(_, _, _, _, _) { Error("unused") },
        unfiled_recipients: fn(_, _) { Error("unused") },
        file: fn(_, _, _) { Error("unused") },
        requested: fn(_, _) { Error("unused") },
        open_counts: fn(_, _) { Error("unused") },
      ),
      images: core_tables.Images(
        payload: fn(_, _) { Ok(None) },
        insert: fn(_, _) { Ok(Nil) },
      ),
      requests: core_tables.Requests(
        last_turn: fn(_, _) { Error("unused") },
        outputs: fn(_, _, _) { Error("unused") },
      ),
      transfers: core_tables.Transfers(occurrence: fn(_, _, _, _) {
        Error("unused")
      }),
    )
  let assert Ok(ledger) = store.start(":memory:", fn(_) { Ok(Nil) }, tables)
  ledger
}

pub fn source_text_preserves_replay_calls_and_handles_null_tool_calls_test() -> Nil {
  assert albedo_lcm.source_text(types.User("hi")) == Ok("[user] hi")
  assert albedo_lcm.source_text(types.Assistant("done"))
    == Ok("[assistant] done")
  assert albedo_lcm.source_text(types.Assistant("")) == Error(Nil)
  assert albedo_lcm.source_text(types.ToolOutput("id1", "out", []))
    == Ok("[tool output id1] out")

  let no_calls =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("content"), dynamic.string("plain answer")),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(no_calls))
    == Ok("[assistant] plain answer")

  let call_item =
    dynamic.properties([
      #(dynamic.string("id"), dynamic.string("call_1")),
      #(dynamic.string("type"), dynamic.string("function")),
      #(
        dynamic.string("function"),
        dynamic.properties([
          #(dynamic.string("name"), dynamic.string("shell")),
          #(dynamic.string("arguments"), dynamic.string("{\"cmd\":\"ls\"}")),
        ]),
      ),
    ])
  let call_only =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("tool_calls"), dynamic.list([call_item])),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(call_only))
    == Ok("[assistant]\n[call shell]\ncmd: ls")

  let text_and_call =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("content"), dynamic.string("Running check")),
        #(dynamic.string("tool_calls"), dynamic.list([call_item])),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(text_and_call))
    == Ok("[assistant] Running check\n\n[call shell]\ncmd: ls")

  let responses_call =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("function_call")),
        #(dynamic.string("call_id"), dynamic.string("fc_1")),
        #(dynamic.string("name"), dynamic.string("read")),
        #(
          dynamic.string("arguments"),
          dynamic.string("{\"path\":\"README.md\"}"),
        ),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(responses_call))
    == Ok("[assistant]\n[call read]\npath: README.md")

  let encrypted_only =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("reasoning")),
        #(dynamic.string("encrypted_content"), dynamic.string("SECRET")),
        #(dynamic.string("summary"), dynamic.list([])),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(encrypted_only)) == Error(Nil)
}

pub fn graph_forget_session_and_saved_in_test() -> Nil {
  let ledger = stub_store()
  let caller = storage.new(ledger, "lcm-memory", graph.tables)
  let ungranted = storage.new(ledger, "other", [])

  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      assert graph.forget_session(db, "missing") == Ok(Nil)
      assert graph.saved_in(caller, db, "s1") == Ok(#(False, 0, []))
      assert case graph.saved_in(ungranted, db, "s1") {
        Error(_) -> True
        Ok(_) -> False
      }
      Ok(Nil)
    })

  let assert Ok(Nil) = graph.initialise(caller)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      let assert Ok(Nil) =
        graph_sql.insert_state(db:, session: Some("s1"), last_seq: 7)
      let assert Ok(_) =
        graph_sql.insert_node(
          db:,
          session: "s1",
          depth: 0,
          first_seq: 1,
          last_seq: 7,
          summary: "leaf one",
          cut_off: 0,
          written_by: None,
          voice: "spec",
        )
      let assert Ok(Nil) =
        graph_sql.insert_state(db:, session: Some("s2"), last_seq: 3)
      let assert Ok(#(True, 7, [node])) = graph.saved_in(caller, db, "s1")
      assert node.summary == "leaf one"
      assert node.first_seq == 1
      assert node.last_seq == 7
      assert graph.forget_session(db, "s1") == Ok(Nil)
      assert graph.saved_in(caller, db, "s1") == Ok(#(True, 0, []))
      assert graph.saved_in(caller, db, "s2") == Ok(#(True, 3, []))
      Ok(Nil)
    })
  assert store.close(ledger) == Ok(Nil)

  let assert Ok(bare) = sqlight.open(":memory:")
  assert graph.forget_session(bare, "s1") == Ok(Nil)
  let _ = albedo_sqlite.close(bare)
  Nil
}
