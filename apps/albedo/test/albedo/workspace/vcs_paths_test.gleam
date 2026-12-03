//// Command output reaches vcs decoded lossily, so a file name that is not
//// UTF-8 arrives with U+FFFD in place of its bytes and may spell another
//// file's name. Such a record is never a path: tracked, ignored and changed
//// paths leave it out, and keep every other record in order. It is still a
//// change: a checkout whose only change is such a file is not clean.

import albedo/workspace/vcs
import albedo_property
import gleam/list
import gleam/option.{Some}
import gleam/string
import qcheck

pub fn a_record_holding_a_replacement_is_not_a_path_test() -> Nil {
  let name =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("b c"),
      qcheck.return("é/f"),
      qcheck.return("x\u{FFFD}"),
      qcheck.return("\u{FFFD}"),
    ])
  use names <- albedo_property.run(
    40,
    albedo_property.sequence([#(1, name)], 0, 6),
  )
  let listed = string.concat(list.map(names, fn(name) { name <> "\u{0}" }))
  let status =
    string.concat(
      list.map(names, fn(name) {
        "1 .M N... 100644 100644 100644 0000 0000 " <> name <> "\u{0}"
      }),
    )
  let shell =
    vcs.Shell(exists: fn(_) { False }, run: fn(command: vcs.Command, _) {
      case list.contains(command.args, "status") {
        True -> Ok("# branch.head trunk\u{0}" <> status)
        False -> Ok(listed)
      }
    })
  let checkout = vcs.GitCheckout("/repo")
  let expected =
    list.filter(names, fn(name) { !string.contains(name, "\u{FFFD}") })
  assert vcs.tracked(shell, checkout, "/repo") == Ok(expected)
  assert vcs.ignored(shell, checkout, "/repo") == Ok(expected)
  assert vcs.changes(shell, checkout) == Ok(expected)
  let assert vcs.Git(changed:, ..) = vcs.repo(shell, checkout)
  assert changed == Some(list.length(names))
}
