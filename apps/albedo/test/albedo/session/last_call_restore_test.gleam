//// The last turn call, rebuilt after a restart (`session_last_call`).
////
//// The cache warmer keeps the session's last call in memory only. After a
//// daemon restart the session rebuilds it from the transcript and the
//// request rows, and the warmer repeats what it is told. The contract
//// (robot-docs/cache-warming.md): the rebuilt request is the one the turn
//// sent, so a ping reads the prefix the provider cached, and a session
//// whose model changed since gets no call at all.
////
//// Defects: a rebuild that drops or reorders a tool round, carries a row
//// written after the call, or differs in any field the provider keys its
//// cache on; a call restored for another model. Generated turn histories
//// (plain answers, python rounds, calls to a tool the model was not
//// offered) run on the in-process harness; its actor is restarted as a
//// daemon restart starts it, asked to rewarm as a restart asks a session
//// that waits on work, and an observing extension reports what it hears.
//// The end-to-end warm suite keeps one restart through a real kernel.

import albedo/history/conversation
import albedo/runtime
import albedo/session
import albedo/session/session_configuration as config
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import albedo_sdk/extension
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Round {
  Plain
  Python
  Unoffered
}

fn round() -> Generator(Round) {
  qcheck.from_generators(qcheck.return(Plain), [
    qcheck.return(Python),
    qcheck.return(Unoffered),
  ])
}

/// An extension that forwards the calls a restart restores.
fn listener(
  restored: Subject(#(extension.SentCall, Int)),
) -> extension.Extension {
  extension.Extension(
    "restore-listener",
    "reports restored calls to the test",
    [],
    [
      extension.ManagedPlugin(fn(_) {
        Ok(
          extension.Managed(..extension.empty(), observe: fn(_, event) {
            case event {
              extension.Restored(call, pings) ->
                process.send(restored, #(call, pings))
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
}

pub fn a_restart_restores_the_request_the_last_turn_sent_test_() -> albedo_property.Timed {
  use <- albedo_property.within(240)
  use rounds <- albedo_property.run(
    6,
    qcheck.generic_list(round(), qcheck.bounded_int(1, 4)),
  )
  let restored = process.new_subject()
  let harness = h.start([], [listener(restored)])
  list.index_map(rounds, fn(round, index) {
    let id = "call_" <> int.to_string(index)
    h.push(harness, case round {
      Plain -> [h.text("answer " <> id)]
      Python -> [
        h.python(id, "print(" <> int.to_string(index) <> ")"),
        h.text("ran " <> id),
      ]
      Unoffered -> [h.call(id, "not_offered", "x"), h.text("refused " <> id)]
    })
    let _ = h.say(harness, "turn " <> id)
    h.idle(harness, 60_000)
  })
  let sent = turn_requests(harness)
  let assert Ok(last) = list.last(sent)
  let harness = h.restart(harness)
  session.rewarm(harness.session)
  let assert Ok(#(call, pings)) = process.receive(restored, 30_000)
    as string.inspect(rounds)
  // The output limit is not part of the cached prefix, and a ping sets its
  // own; the turn's was filled in on its way out.
  assert types.Request(..call.request, max_output_tokens: None)
    == types.Request(..last, max_output_tokens: None)
    as string.inspect(rounds)
  assert pings == 0
  h.stop(harness)
}

/// A model chosen after the last turn makes that call another model's:
/// nothing is restored, so nothing warms a prefix the next turn will not
/// read.
pub fn a_model_changed_after_the_call_restores_nothing_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let restored = process.new_subject()
  let harness = h.start([h.text("first answer")], [listener(restored)])
  let _ = h.say(harness, "a turn")
  h.idle(harness, 60_000)
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: Some("another-model"),
        effort: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        persona: None,
        apply_persona_defaults: False,
        persona_snapshot: None,
      ),
      None,
    )
  let harness = h.restart(harness)
  session.rewarm(harness.session)
  // The restore runs in the actor; a call answered after it shows it ran.
  let _ = h.session_summary(harness)
  assert process.receive(restored, 2000) == Error(Nil)
  h.stop(harness)
}

/// The requests that carried a turn, oldest first: not title requests.
fn turn_requests(harness: h.Harness) -> List(types.Request) {
  h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
}
