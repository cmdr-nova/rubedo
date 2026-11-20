//// git's worktree listing read back from what `git worktree list
//// --porcelain -z` writes. The defects: a path split at a space, newline
//// or non-ASCII text, a block boundary lost so two worktrees merge, a
//// branch whose name holds `refs/heads/` cut again, a detached or bare
//// worktree given a branch, and the main worktree not named default. A
//// scripted runner stands in for git; the parser is all there is to test.

import albedo_ext_git/extension
import albedo_property
import albedo_sdk/local_command
import albedo_sdk/worktree
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

type Listed {
  Listed(
    path: String,
    head: String,
    branch: Option(String),
    extra: List(String),
  )
}

fn name() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return(" "),
      qcheck.return("\n"),
      qcheck.return("é"),
      qcheck.return("worktree "),
      qcheck.return("refs/heads/"),
      qcheck.return("-"),
      qcheck.return("x"),
    ])
  use pieces <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 4)))
  "w" <> string.concat(pieces)
}

fn listed() -> Generator(Listed) {
  use leaf <- qcheck.bind(name())
  use head <- qcheck.bind(
    qcheck.from_generators(
      qcheck.return("0123456789abcdef0123456789abcdef01234567"),
      [
        qcheck.return("fedcba9876543210fedcba9876543210fedcba98"),
      ],
    ),
  )
  use branch <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [qcheck.map(name(), Some)]),
  )
  use extra <- qcheck.map(qcheck.generic_list(
    qcheck.from_generators(qcheck.return("locked"), [
      qcheck.return("locked in use"),
      qcheck.return("prunable gitdir file points to non-existent location"),
    ]),
    qcheck.bounded_int(0, 2),
  ))
  Listed(string.replace(leaf, "/", "_"), head, branch, extra)
}

fn listing() -> Generator(List(Listed)) {
  use entries <- qcheck.map(qcheck.generic_list(
    listed(),
    qcheck.bounded_int(1, 5),
  ))
  // git lists the main worktree first; the others live elsewhere.
  list.index_map(entries, fn(entry, index) {
    case index {
      0 -> Listed(..entry, path: "/repo")
      _ ->
        Listed(
          ..entry,
          path: "/trees/" <> string.inspect(index) <> "/" <> entry.path,
        )
    }
  })
}

fn porcelain(entries: List(Listed)) -> String {
  entries
  |> list.map(fn(entry) {
    let branch = case entry.branch {
      Some(name) -> ["branch refs/heads/" <> name]
      None -> ["detached"]
    }
    list.flatten([
      ["worktree " <> entry.path, "HEAD " <> entry.head],
      branch,
      entry.extra,
    ])
    |> list.map(fn(field) { field <> "\u{0}" })
    |> string.concat
    |> string.append("\u{0}")
  })
  |> string.concat
}

pub fn the_listing_reads_back_every_worktree_test() -> Nil {
  use entries <- albedo_property.run(300, listing())
  let output = porcelain(entries)
  let run = fn(command: local_command.Command) {
    case command.args {
      ["--no-optional-locks", "worktree", "list", "--porcelain", "-z"] ->
        Ok(local_command.Exited(0, output))
      _ -> Error(Nil)
    }
  }
  let assert Ok(found) =
    extension.provider().list(run, worktree.Repo("git", "/repo", "/repo", ""))
  assert list.length(found) == list.length(entries)
  list.zip(entries, found)
  |> list.index_map(fn(pair, index) {
    let #(entry, read) = pair
    assert read.path == Some(entry.path)
    assert read.name
      == case index {
        0 -> "default"
        _ -> {
          let assert Ok(leaf) = list.last(string.split(entry.path, "/"))
          leaf
        }
      }
    assert read.revision == Some(string.slice(entry.head, 0, 8))
    assert read.branch == entry.branch
  })
  Nil
}

/// The worked example: a branch whose own name holds `refs/heads/`.
pub fn worktree_list_preserves_branch_name_test() -> Nil {
  let run = fn(command: local_command.Command) {
    case command.args {
      ["--no-optional-locks", "worktree", "list", "--porcelain", "-z"] ->
        Ok(local_command.Exited(
          0,
          "worktree /repo\u{0}HEAD 123456789\u{0}branch refs/heads/main\u{0}\u{0}worktree /other\u{0}HEAD 234567890\u{0}branch refs/heads/topic/refs/heads/example\u{0}\u{0}",
        ))
      _ -> Error(Nil)
    }
  }
  let assert Ok([_, entry]) =
    extension.provider().list(run, worktree.Repo("git", "/repo", "/repo", ""))
  assert entry.branch == Some("topic/refs/heads/example")
}
