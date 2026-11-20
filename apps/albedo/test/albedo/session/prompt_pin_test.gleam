//// The system prompt a session sent stays pinned until compaction: a
//// reload or a restart that changes the capabilities sends a capabilities
//// note instead, and the next compaction releases the pin.
////
//// Defects: a reload or restart that rewrites the sent instructions, which
//// defeats the provider's prompt cache; a pin that survives compaction; a
//// capabilities note that repeats on every restart or quotes a skill's
//// body. On the in-process turn harness with the skills and rolling
//// extensions and a workspace skill the test edits; `h.restart` stops the
//// session actor and starts another on the same store.

import albedo/session
import albedo/support/turn_harness as h
import albedo_ext_commands
import albedo_ext_rolling
import albedo_ext_skills
import albedo_file
import albedo_model as types
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn skill(harness: h.Harness, name: String, description: String) -> Nil {
  let path = harness.workspace <> "/.agents/skills/" <> name <> "/SKILL.md"
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) =
    albedo_file.write_private(path, <<
      "---\nname: ",
      name:utf8,
      "\ndescription: ",
      description:utf8,
      "\n---\nBODY_MUST_NOT_AUTOLOAD\n",
    >>)
  Nil
}

fn turn(harness: h.Harness, prompt: String) -> types.Request {
  h.push(harness, [h.text("older conversation summary")])
  let _ = h.say(harness, prompt)
  h.idle(harness, 20_000)
  let assert Ok(last) =
    h.requests(harness)
    |> list.filter(fn(request) { !h.is_title(request) })
    |> list.last
  last
}

fn notes(request: types.Request) -> List(String) {
  list.filter_map(request.input, fn(input) {
    case input {
      types.User(text) ->
        case string.contains(text, "origin=\"capabilities changed\"") {
          True -> Ok(text)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

pub fn the_sent_system_prompt_stays_until_compaction_test() -> Nil {
  let harness =
    h.start([], [
      albedo_ext_commands.extension(),
      albedo_ext_skills.extension(),
      albedo_ext_rolling.extension(),
    ])
  skill(harness, "demo", "first description")
  let first = turn(harness, "first turn")
  let assert Some(sent) = first.instructions
  assert string.contains(sent, "first description")

  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after reload")
  assert reloaded.instructions == Some(sent)
  let assert [note] = notes(reloaded)
  assert string.contains(note, "updated description")
  assert !string.contains(note, "first description")
  assert !string.contains(note, "BODY_MUST_NOT_AUTOLOAD")

  // A change made while no actor ran reaches the next one as a note, once.
  session.close(harness.session)
  skill(harness, "demo", "edited while stopped")
  let harness = h.reopen(harness)
  let restarted = turn(harness, "after restart")
  assert restarted.instructions == Some(sent)
  let restarted_notes = notes(restarted)
  assert list.count(restarted_notes, string.contains(_, "edited while stopped"))
    == 1
  let harness = h.restart(harness)
  let again = turn(harness, "unchanged restart")
  assert again.instructions == Some(sent)
  assert notes(again) == restarted_notes

  h.push(harness, list.repeat(h.text("older conversation summary"), 4))
  let assert Ok(report) = session.compact_session(harness.session, None)
  assert report.state == "compacted"
  let released = turn(harness, "after compaction")
  let assert Some(instructions) = released.instructions
  assert string.contains(instructions, "edited while stopped")
  assert !string.contains(instructions, "first description")
  let later = turn(harness, "pin stays released")
  assert later.instructions == Some(instructions)
  h.stop(harness)
}

/// A reload while no kernel runs announced the change twice: the reload
/// saved no known prompt without a composition, so the kernel the next turn
/// opened found the old prompt and recorded a second note.
pub fn a_reload_without_a_kernel_sends_one_note_test() -> Nil {
  let harness =
    h.start([], [albedo_ext_commands.extension(), albedo_ext_skills.extension()])
  skill(harness, "demo", "first description")
  let first = turn(harness, "first turn")
  skill(harness, "demo", "updated description")
  let assert Ok(_) = session.reload(harness.session)
  let reloaded = turn(harness, "after reload")
  assert reloaded.instructions == first.instructions
  let assert [note] = notes(reloaded)
  assert string.contains(note, "updated description")
  h.stop(harness)
}
