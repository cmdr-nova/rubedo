//// An in-band memory obeys the session's compaction policy and the turn's
//// output limit, as a summary the fold writes from rows does.

import albedo_ext_persistent_agent/forming
import albedo_property
import albedo_sdk/compaction_prompt.{Augment, Policy, ReplaceSystem}
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn a_memory_follows_the_policy_and_the_turns_output_limit_test() -> Nil {
  let policy =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(qcheck.non_empty_string(), fn(text) {
        Some(Policy(Augment, text))
      }),
      qcheck.map(qcheck.non_empty_string(), fn(text) {
        Some(Policy(ReplaceSystem, text))
      }),
    ])
  use #(text, policy, sent, limit) <- albedo_property.run(
    200,
    qcheck.tuple4(
      qcheck.string(),
      policy,
      qcheck.option_from(qcheck.bounded_int(1, 40_000)),
      qcheck.bounded_int(1, 40_000),
    ),
  )
  let asked = forming.instructions(text, policy)
  assert case policy, asked {
    None, _ -> asked == Some(text)
    Some(Policy(Augment, custom)), Some(asked) ->
      string.starts_with(asked, text) && string.ends_with(asked, custom)
    Some(Policy(Augment, _)), None -> False
    Some(Policy(ReplaceSystem, _)), _ -> asked == None
  }
  let cap = forming.output_cap(sent, limit)
  assert cap <= limit
  assert case sent {
    Some(sent) -> cap <= sent && { cap == limit || cap == sent }
    None -> cap == limit
  }
}
