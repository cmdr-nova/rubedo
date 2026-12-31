//// Manual compaction with the rolling strategy, on a session with a real
//// store, runtime, and model loop.
////
//// Defects: compaction that rewrites or drops durable transcript rows; a
//// next turn that does not read the summary; a projected prefix that
//// changes from one turn to the next after compaction, which defeats the
//// provider's prompt cache. The provider is scripted.

import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/session
import albedo/session/history/session_namespace
import albedo/support/turn_harness as h
import albedo_clock
import albedo_ext_lcm
import albedo_ext_rolling
import albedo_ext_run
import albedo_file
import albedo_model as types
import albedo_sdk/extension
import albedo_wire/sessions as wire
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn turn_requests(harness: h.Harness) -> List(types.Request) {
  h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
}

fn turn(harness: h.Harness, prompt: String) -> types.Request {
  let _ = h.say(harness, prompt)
  h.idle(harness, 20_000)
  let assert Ok(last) = list.last(turn_requests(harness))
  last
}

pub fn compaction_keeps_the_transcript_and_later_turns_share_a_prefix_test() -> Nil {
  let harness =
    h.start(list.repeat(h.text("older conversation summary"), 12), [
      albedo_ext_rolling.extension(),
    ])
  list.each(["first turn", "second turn", "third turn", "fourth turn"], fn(p) {
    let _ = turn(harness, p)
    Nil
  })
  let before = h.transcript(harness)
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == wire.CompactionResultStateCompacted
  assert report.effective_strategy == Some("rolling")
  assert !report.selection_applied
  let assert Some(observation) = report.observation
  assert observation.evicted > 0
  assert string.contains(observation.summary, "older conversation summary")
  // Durable rows stay as they were; compaction only adds.
  assert list.take(h.transcript(harness), list.length(before)) == before
  let fifth = turn(harness, "fifth turn")
  assert string.contains(
    string.inspect(fifth.input),
    "[older conversation summary;",
  )
  let sixth = turn(harness, "sixth turn")
  assert list.take(sixth.input, list.length(fifth.input)) == fifth.input
  h.stop(harness)
}

fn choose_coding_lcm(harness: h.Harness) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let changed =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: None,
        effort: None,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(
          Some(Some(dict.from_list([#("coding-lcm", Some(True))]))),
          None,
          None,
          None,
        ),
        catalog_revision: None,
        prompts: None,
        assistant_name: None,
        live_output: None,
      ),
      None,
    )
  let assert Ok(_) = changed
  Nil
}

fn kernel(harness: h.Harness) -> session_namespace.KernelObservation {
  let assert Ok(read) = session.status_read(harness.session)
  read.kernel
}

fn lcm_harness(first: List(h.Reply)) -> h.Harness {
  h.start_with_optional(
    list.append(first, list.repeat(h.text("older conversation summary"), 12)),
    [
      albedo_ext_rolling.extension(),
      albedo_ext_lcm.memory_extension(),
      albedo_ext_lcm.extension(),
    ],
    ["coding-lcm"],
  )
}

/// Saving a strategy is separate from applying it: compaction naming the
/// saved strategy applies it, and keeps the kernel that already runs.
pub fn compaction_applies_the_saved_strategy_and_keeps_the_kernel_test() -> Nil {
  let harness = lcm_harness([h.text("hello"), h.python("c1", "kept = 1")])
  let _ = turn(harness, "first turn")
  let _ = turn(harness, "open the kernel")
  let assert Some(before) = kernel(harness).instance_id
  choose_coding_lcm(harness)
  let assert Ok(report) =
    session.compact_session(harness.session, Some("coding-lcm"))
  assert report.selection_applied
  assert report.effective_strategy == Some("coding-lcm")
  assert report.state == wire.CompactionResultStateCompacted
  assert kernel(harness).instance_id == Some(before)
  h.stop(harness)
}

/// A session that never ran a cell compacts without opening a kernel.
pub fn compacting_a_session_without_cells_opens_no_kernel_test() -> Nil {
  let harness = lcm_harness([])
  let _ = turn(harness, "first turn")
  let _ = turn(harness, "second turn")
  choose_coding_lcm(harness)
  let assert Ok(report) =
    session.compact_session(harness.session, Some("coding-lcm"))
  assert report.state == wire.CompactionResultStateCompacted
  assert kernel(harness).instance_id == None
  h.stop(harness)
}

/// Drive the same callback a cache timer receives, without a wall-clock wait.
/// A previous turn's timer must not fold the latest turn. The current one
/// must fold once even with a live job and leave that job running.
pub fn idle_compaction_spends_only_the_latest_call_and_keeps_jobs_test() -> Nil {
  let calls = process.new_subject()
  let folded = process.new_subject()
  let notified = process.new_subject()
  let other =
    extension.Extension(
      "other-observer",
      "",
      [],
      [
        extension.ManagedPlugin(fn(_) {
          Ok(
            extension.Managed(..extension.empty(), observe: fn(_, event) {
              case event {
                extension.IdleDue(..) -> process.send(notified, -1)
                _ -> Nil
              }
            }),
          )
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let policy =
    extension.Extension(
      "test-cache",
      "",
      [],
      [
        extension.ManagedPlugin(fn(_) {
          Ok(
            extension.Managed(..extension.empty(), observe: fn(handle, event) {
              case event {
                extension.CallSent(_) -> process.send(calls, handle)
                extension.IdleDue(tag, _) -> process.send(notified, tag)
                extension.Compacted -> process.send(folded, Nil)
                _ -> Nil
              }
            }),
          )
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let harness =
    h.start_with_catalog(
      [
        h.text("first"),
        h.text("second"),
        h.text("third"),
        h.python("start", "job = run('sleep', '120')"),
        h.text("running"),
        ..list.repeat(h.text("older conversation summary"), 5)
      ],
      [
        albedo_ext_rolling.extension(),
        albedo_ext_run.extension(),
        other,
        policy,
      ],
      h.Catalog([#(h.brief, [])], None),
    )
  list.each(["one", "two", "three", "start job"], fn(prompt) {
    let _ = turn(harness, prompt)
    Nil
  })
  let assert Ok(old) = process.receive(calls, 1000)
  let assert Ok(_) = process.receive(calls, 1000)
  let assert Ok(_) = process.receive(calls, 1000)
  let assert Ok(_) = process.receive(calls, 1000)
  let assert Ok(current) = process.receive(calls, 1000)
  let now = albedo_clock.system_ms()
  let latest = now + 60_000
  let fold = extension.IdleRequest(now, latest, extension.Compact)
  old.after_idle(fold)
  current.after_idle(extension.IdleRequest(
    now - 100,
    now - 1,
    extension.Compact,
  ))
  current.after_idle(extension.IdleRequest(latest, latest, extension.Notify(1)))
  current.after_idle(extension.IdleRequest(now, latest, extension.Notify(2)))
  let assert Ok(2) = process.receive(notified, 5000)
  assert process.receive(notified, 0) == Error(Nil)
  h.idle(harness, 20_000)
  assert process.receive(folded, 0) == Error(Nil)
  assert current.awaited()
  let assert Ok(before) = list.last(turn_requests(harness))
  current.after_idle(fold)
  let assert Ok(Nil) = process.receive(folded, 20_000)
  assert current.awaited()
  let assert Ok(summary) = list.last(turn_requests(harness))
  assert summary.instructions == before.instructions
  assert summary.tools == before.tools
  assert list.take(summary.input, list.length(before.input)) == before.input
  let next = turn(harness, "after idle compaction")
  assert string.contains(
    string.inspect(next.input),
    "[older conversation summary;",
  )
  // Enrolling after the last call also fences the pending timer.
  let assert Ok(pending) = process.receive(calls, 1000)
  let marker = harness.home <> "/mesh/protected/" <> harness.id
  let assert Ok(_) = albedo_file.make_parent(marker)
  let assert Ok(_) = albedo_file.create_private_synced(marker, <<>>)
  let sent = turn_requests(harness)
  pending.after_idle(fold)
  h.idle(harness, 20_000)
  assert turn_requests(harness) == sent
  h.stop(harness)
}
