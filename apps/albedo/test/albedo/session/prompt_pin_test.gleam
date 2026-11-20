//// The system prompt a session sent stays pinned until compaction: a
//// reload that changes the capabilities sends a capabilities note instead.
////
//// On the in-process turn harness with the skills extension and a
//// workspace skill the test edits.

import albedo/session
import albedo/support/turn_harness as h
import albedo_ext_commands
import albedo_ext_skills
import albedo_file
import albedo_model as types
import gleam/list
import gleam/option.{Some}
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
