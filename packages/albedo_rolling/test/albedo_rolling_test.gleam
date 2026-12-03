//// Unit checks for `albedo_rolling`'s session deletion guard and `View.folds`
//// accounting across prior-fold and resumed states.

import albedo_model as types
import albedo_model/size
import albedo_rolling
import albedo_rolling/generated/sql/state_sql
import albedo_sdk/compaction
import albedo_sdk/core_tables
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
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
  let assert Ok(ledger) =
    store.start(":memory:", state_sql.initialise_schema, tables)
  ledger
}

fn test_context(
  ledger: store.Store,
  session: String,
  prior: compaction.Prior,
) -> compaction.Context {
  let route = size.Route("stub", "stub-model", fn(_) { None })
  compaction.Context(
    canonical_prefix: None,
    session:,
    model: "stub-model",
    source: "src",
    capacity: Some(compaction.Capacity(10_000, "catalog")),
    session_window: None,
    force: False,
    summarize: fn(_) { Error(compaction.Failed("unused")) },
    prior: fn(_) { Ok(prior) },
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() { False },
    current: None,
    storage: storage.new(ledger, "rolling", albedo_rolling.tables),
    sizing: compaction.estimated_sizing(route, "", []),
  )
}

pub fn forget_session_succeeds_without_rolling_table_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  assert albedo_rolling.forget_session(db, "missing") == Ok(Nil)
  assert albedo_rolling.truncate(db, "missing") == Ok(Nil)
  let _ = albedo_sqlite.close(db)
  Nil
}

pub fn forget_session_deletes_only_named_session_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) = state_sql.initialise_schema(db)
  let assert Ok(Nil) =
    state_sql.save_state(
      db:,
      session: Some("s1"),
      summary: "first",
      users: 1,
      source_hash: "h1",
    )
  let assert Ok(Nil) =
    state_sql.save_state(
      db:,
      session: Some("s2"),
      summary: "second",
      users: 1,
      source_hash: "h2",
    )

  assert albedo_rolling.forget_session(db, "s1") == Ok(Nil)
  assert state_sql.load_state(db:, session: "s1") == Ok([])
  assert state_sql.load_state(db:, session: "s2")
    == Ok([state_sql.LoadStateRow("second", 1, "h2")])
  let _ = albedo_sqlite.close(db)
  Nil
}

pub fn project_folds_counts_prior_folds_and_resumed_prefix_test() -> Nil {
  let ledger = stub_store()
  let strategy =
    albedo_rolling.strategy(fn() { Ok(albedo_rolling.Config(None, 80, 25)) })

  // Without a saved rolling summary, View.folds counts prior folds.
  let no_fold_ctx =
    test_context(
      ledger,
      "s-none",
      compaction.Prior([], [types.User("hello")], Some(0)),
    )
  let assert Ok(no_fold_view) =
    strategy.project(no_fold_ctx, [types.User("hello")])
  assert no_fold_view.folds == 0

  let prior_folds = [types.User("fold 1"), types.User("fold 2")]
  let with_folds_ctx =
    test_context(
      ledger,
      "s-prior",
      compaction.Prior(prior_folds, [types.User("hello")], Some(2)),
    )
  let assert Ok(with_folds_view) =
    strategy.project(with_folds_ctx, [types.User("hello")])
  assert with_folds_view.folds == 2

  // With a resumed summary and user messages evicted, folds = summary(1) + recap(1).
  let evicted_with_user = [types.User("u0"), types.Assistant("a0")]
  let cut = compaction.cut_of(evicted_with_user)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      state_sql.save_state(
        db:,
        session: Some("s-recap"),
        summary: "older summary",
        users: cut.users,
        source_hash: "users:" <> cut.fingerprint,
      )
    })
  let tail = [types.User("u1"), types.Assistant("a1")]
  let resumed_recap_ctx =
    test_context(
      ledger,
      "s-recap",
      compaction.Prior(
        [],
        [types.User("u0"), types.Assistant("a0"), ..tail],
        Some(0),
      ),
    )
  let assert Ok(recap_view) =
    strategy.project(resumed_recap_ctx, [
      types.User("u0"),
      types.Assistant("a0"),
      ..tail
    ])
  assert recap_view.folds == 2

  // With a resumed summary and no user messages evicted (legacy cut), folds = summary(1).
  let evicted_no_user = [types.Assistant("a0")]
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      state_sql.save_state(
        db:,
        session: Some("s-no-recap"),
        summary: "legacy summary",
        users: 1,
        source_hash: compaction.fingerprint(#("src", evicted_no_user)),
      )
    })
  let resumed_plain_ctx =
    test_context(
      ledger,
      "s-no-recap",
      compaction.Prior([], [types.Assistant("a0"), ..tail], Some(0)),
    )
  let assert Ok(plain_view) =
    strategy.project(resumed_plain_ctx, [types.Assistant("a0"), ..tail])
  assert plain_view.folds == 1
  assert store.close(ledger) == Ok(Nil)
}
