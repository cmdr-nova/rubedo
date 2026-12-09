//// git's worktree listing read back from what `git worktree list
//// --porcelain -z` writes. The defects: a path split at a space, newline
//// or non-ASCII text, a block boundary lost so two worktrees merge, a
//// branch whose name holds `refs/heads/` cut again, a detached or bare
//// worktree given a branch, and the main worktree not named default. A
//// scripted runner stands in for git; the parser is all there is to test.

import albedo_bytes/ids
import albedo_ext_git/extension
import albedo_property
import albedo_sdk/local_command
import albedo_sdk/worktree
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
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

fn ref_name_gen() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("feat"), [
      qcheck.return("topic/1"),
      qcheck.return("main"),
      qcheck.return("a-b"),
    ])
  use parts <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 3)))
  string.join(parts, "/")
}

fn create_case_gen() -> Generator(
  #(Option(String), Option(String), Bool, String),
) {
  qcheck.tuple4(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(ref_name_gen(), Some),
    ]),
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(ref_name_gen(), Some),
    ]),
    qcheck.from_generators(qcheck.return(True), [qcheck.return(False)]),
    qcheck.map(name(), fn(n) { "/tmp/trees/" <> string.replace(n, "\n", "_") }),
  )
}

pub fn create_uses_double_dash_separators_property_test() -> Nil {
  use #(branch, revision, branch_exists, path) <- albedo_property.run(
    150,
    create_case_gen(),
  )
  let spec = worktree.CreateSpec(path:, name: "wt", revision:, branch:)
  let run = simulate_create(_, branch, revision, branch_exists, path)
  let assert Ok(#(Some("deadbeef"), got_branch)) =
    extension.provider().create(
      run,
      worktree.Repo("git", "/repo", "/repo", ""),
      spec,
    )
  assert got_branch == branch
}

fn simulate_create(
  command: local_command.Command,
  branch: Option(String),
  revision: Option(String),
  branch_exists: Bool,
  path: String,
) -> Result(local_command.Outcome, Nil) {
  case command.args {
    ["--no-optional-locks", "show-ref", "--verify", "--quiet", "--", ref] -> {
      assert Some("refs/heads/" <> ref_unprefix(ref)) == Some(ref)
      Ok(local_command.Exited(show_ref_status(branch_exists), ""))
    }
    ["worktree", "add", "--", got_path, got_branch] -> {
      assert branch_exists
      assert got_path == path
      assert Some(got_branch) == branch
      assert revision == None
      Ok(local_command.Exited(0, ""))
    }
    ["worktree", "add", "-b", got_branch, "--", got_path] -> {
      assert !branch_exists
      assert got_path == path
      assert Some(got_branch) == branch
      assert revision == None
      Ok(local_command.Exited(0, ""))
    }
    ["worktree", "add", "-b", got_branch, "--", got_path, got_rev] -> {
      assert got_path == path
      assert Some(got_branch) == branch
      assert Some(got_rev) == revision
      Ok(local_command.Exited(0, ""))
    }
    ["worktree", "add", "--detach", "--", got_path] -> {
      assert branch == None
      assert revision == None
      assert got_path == path
      Ok(local_command.Exited(0, ""))
    }
    ["worktree", "add", "--detach", "--", got_path, got_rev] -> {
      assert branch == None
      assert Some(got_rev) == revision
      assert got_path == path
      Ok(local_command.Exited(0, ""))
    }
    ["--no-optional-locks", "rev-parse", "--short", "HEAD", "--"] ->
      Ok(local_command.Exited(0, "deadbeef\n"))
    _ -> Error(Nil)
  }
}

fn show_ref_status(branch_exists: Bool) -> Int {
  case branch_exists {
    True -> 0
    False -> 1
  }
}

fn ref_unprefix(ref: String) -> String {
  case ref {
    "refs/heads/" <> rest -> rest
    _ -> ref
  }
}

pub fn create_rejects_leading_dash_refs_before_invoking_git_property_test() -> Nil {
  let bad_case =
    qcheck.tuple2(
      qcheck.map(ref_name_gen(), fn(r) { "-" <> r }),
      qcheck.from_generators(qcheck.return(True), [qcheck.return(False)]),
    )
  use #(bad_ref, in_branch) <- albedo_property.run(80, bad_case)
  let spec = case in_branch {
    True ->
      worktree.CreateSpec(
        path: "/tmp/wt",
        name: "wt",
        revision: Some("main"),
        branch: Some(bad_ref),
      )
    False ->
      worktree.CreateSpec(
        path: "/tmp/wt",
        name: "wt",
        revision: Some(bad_ref),
        branch: Some("feat"),
      )
  }
  let never_called = fn(_: local_command.Command) {
    panic as "git should not be executed for leading-dash ref"
  }
  assert result.is_error(extension.provider().create(
    never_called,
    worktree.Repo("git", "/repo", "/repo", ""),
    spec,
  ))
}

pub fn remove_guards_detached_commits_and_fails_closed_property_test() -> Nil {
  let dir = "/tmp/albedo_ext_git_test_" <> ids.random_hex(6)
  let assert Ok(Nil) = worktree.ensure_dir(dir)
  let outcome =
    qcheck.from_generators(qcheck.return(Ok("")), [
      qcheck.return(Ok("refs/heads/main\n")),
      qcheck.return(Error(Nil)),
    ])
  let gen =
    qcheck.tuple2(
      outcome,
      qcheck.from_generators(qcheck.return(True), [qcheck.return(False)]),
    )
  albedo_property.run(60, gen, fn(pair) {
    let #(for_each_outcome, force) = pair
    let res =
      extension.provider().remove(
        simulate_remove(_, for_each_outcome, force, dir),
        worktree.Repo("git", "/repo", "/repo", ""),
        "wt",
        dir,
        force,
      )
    case force, for_each_outcome {
      True, _ -> {
        assert res == Ok(Nil)
      }
      False, Ok("refs/heads/main\n") -> {
        assert res == Ok(Nil)
      }
      False, _ -> {
        assert result.is_error(res)
      }
    }
  })
  let _ = worktree.delete_tree(dir)
  Nil
}

fn simulate_remove(
  command: local_command.Command,
  for_each_outcome: Result(String, Nil),
  force: Bool,
  dir: String,
) -> Result(local_command.Outcome, Nil) {
  case command.args {
    [
      "--no-optional-locks",
      "for-each-ref",
      "--contains",
      "HEAD",
      "--format=%(refname)",
      "--",
      "refs/heads",
      "refs/tags",
    ] -> {
      assert !force
      case for_each_outcome {
        Ok(out) -> Ok(local_command.Exited(0, out))
        Error(Nil) -> Ok(local_command.Exited(128, "fatal: bad HEAD"))
      }
    }
    ["worktree", "remove", "--force", "--", got_path] -> {
      assert force
      assert got_path == dir
      Ok(local_command.Exited(0, ""))
    }
    ["worktree", "remove", "--", got_path] -> {
      assert !force
      assert got_path == dir
      Ok(local_command.Exited(0, ""))
    }
    _ -> Error(Nil)
  }
}
