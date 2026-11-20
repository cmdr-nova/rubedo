//// jj's workspace listing read back from what its `workspace list`
//// template writes. The defects: a workspace name split at a space or
//// non-ASCII text, a line without its change id taken for a workspace,
//// the default workspace looked up instead of placed at the repository
//// root, and another workspace's root taken from the wrong lookup. A
//// scripted runner stands in for jj; worktree detection against a real jj
//// repository is in the daemon's worktree_vcs_test. The worktrees
//// end-to-end scenarios cover the extension through a daemon.

import albedo_ext_jj/extension
import albedo_property
import albedo_sdk/local_command
import albedo_sdk/worktree
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

fn name() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return(" "),
      qcheck.return("é"),
      qcheck.return("-"),
      qcheck.return("default"),
      qcheck.return("x"),
    ])
  use pieces <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 4)))
  "w" <> string.concat(pieces) <> "z"
}

/// Workspaces with distinct names, the default one first or not at all.
fn workspaces() -> Generator(List(#(String, String))) {
  use names <- qcheck.bind(qcheck.generic_list(name(), qcheck.bounded_int(0, 5)))
  use default <- qcheck.map(qcheck.bool())
  let names = list.unique(names)
  let names = case default {
    True -> ["default", ..names]
    False -> names
  }
  list.index_map(names, fn(name, index) {
    #(name, string.slice("kxyzmnop" <> string.inspect(index), 0, 8))
  })
}

pub fn the_listing_reads_back_every_workspace_test() -> Nil {
  use listed <- albedo_property.run(300, workspaces())
  let output =
    listed
    |> list.map(fn(pair) { pair.0 <> "\t" <> pair.1 <> "\n" })
    |> string.concat
    // A blank line and a line without a change are not workspaces.
    |> string.append("\nstray\n")
  let run = fn(command: local_command.Command) {
    case command.args {
      ["workspace", "list", ..] -> Ok(local_command.Exited(0, output))
      ["workspace", "root", "--name", name, ..] ->
        Ok(local_command.Exited(0, "/trees/" <> name <> "\n"))
      _ -> Error(Nil)
    }
  }
  let assert Ok(found) =
    extension.provider().list(run, worktree.Repo("jj", "/repo", "/repo", ""))
  assert found
    == list.map(listed, fn(pair) {
      worktree.VcsEntry(
        name: pair.0,
        path: case pair.0 {
          "default" -> Some("/repo")
          other -> Some("/trees/" <> other)
        },
        revision: Some(pair.1),
        branch: None,
      )
    })
}
