//// What the folder picker shows comes from real directories and the real
//// git and jj (robot-docs/workspaces.md): a plain tree, a git repository's
//// branch, commit, changes and detached HEAD, an unborn one, and a colocated
//// jj repository, which wins over its git, names the bookmark @ works on, and
//// is browsed without writing a jj operation. Paths expand `~` and refuse the
//// rest. A stub would not catch a mismatch with what git and jj really write,
//// so these run them in scratch directories; the HTTP adapter over these
//// values is a thin projection. The jj cases skip when jj is not installed.

import albedo/workspace/folders.{type TreeItem}
import albedo/workspace/local_run
import albedo/workspace/vcs.{Bookmark, Git, Jj}
import albedo_env
import albedo_sdk/settings
import albedo_sdk/worktree as contract
import gleam/dynamic.{type Dynamic}
import gleam/float
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn run(program: String, args: List(String), cwd: String) -> String {
  let assert Ok(output) =
    contract.exec(local_run.run, program, args, cwd, 30_000)
  output
}

fn git(args: List(String), cwd: String) -> String {
  run("git", ["-c", "user.name=t", "-c", "user.email=t@t", ..args], cwd)
}

fn scratch(name: String) -> String {
  let dir = contract.join_path(settings.home(), "folders-" <> name)
  let _ = contract.delete_tree(dir)
  let assert Ok(Nil) = contract.ensure_dir(dir)
  dir
}

fn write(path: String, text: String) -> Nil {
  let _ = contract.ensure_dir(dirname(path))
  let _ = write_file(path, text)
  Nil
}

pub fn a_plain_tree_lists_directories_and_previews_two_levels_test() -> Nil {
  let root = scratch("plain")
  list.each(["beta", "Alpha", ".hidden", "gamma/one", "gamma/two"], fn(name) {
    let _ = contract.ensure_dir(contract.join_path(root, name))
  })
  list.each(["a", "b", "c", "d", "e", "f"], fn(name) {
    write(root <> "/gamma/" <> name <> ".py", "x = 1\n")
  })
  write(root <> "/notes.txt", "not a directory\n")
  let _ = make_symlink(root <> "/beta", root <> "/zeta")

  let assert Ok(listed) = folders.directory(root <> "/./gamma/../", False)
  assert listed.location == root
  assert list.map(listed.items, fn(item) { #(item.name, item.hidden, item.vcs) })
    == [
      #(".hidden", True, None),
      #("Alpha", False, None),
      #("beta", False, None),
      #("gamma", False, None),
      #("zeta", False, None),
    ]

  let assert Ok(preview) = folders.observe_preview(root)
  assert preview.repository == None
  assert preview.languages == []
  assert preview.more == 0
  assert list.map(preview.tree, fn(item) { #(item.name, kind(item)) })
    == [
      #("Alpha", "directory"),
      #("beta", "directory"),
      #("gamma", "directory"),
      #("zeta", "symlink"),
      #("notes.txt", "file"),
    ]
  let assert [_, _, gamma, _, notes] = preview.tree
  assert list.map(gamma.children, fn(child) { child.name })
    == ["one", "two", "a.py", "b.py"]
  assert gamma.more == 4
  let assert [one, _, a, _] = gamma.children
  assert one.children == []
  assert a.language == Some("Python")
  assert notes.language == Some("Text")
}

pub fn a_git_repository_reports_branch_changes_and_detached_head_test() -> Nil {
  let root = scratch("git")
  let repo = root <> "/project"
  write(repo <> "/src/main.go", string.repeat("package main\n", 30))
  write(repo <> "/src/util.go", string.repeat("package main\n", 30))
  write(repo <> "/script.py", string.repeat("print(1)\n", 10))
  write(repo <> "/data.json", string.repeat("{}\n", 500))
  write(repo <> "/.gitignore", "build/\n")
  git(["init", "-q", "-b", "trunk"], repo)
  git(["add", "."], repo)
  git(["commit", "-q", "-m", "one"], repo)
  write(repo <> "/src/main.go", "package main // edited\n")
  write(repo <> "/src/new.go", "package main\n")
  write(repo <> "/build/out.o", "ignored\n")
  let commit = string.trim(git(["rev-parse", "--short", "HEAD"], repo))

  let assert Ok(listed) = folders.directory(root, False)
  let assert [project] = listed.items
  assert project.vcs == Some("git")
  let assert Ok(inside) = folders.observe_preview(repo <> "/src")
  let assert Some(Git(root: found_root, branch:, commit: found, changed:, ..)) =
    inside.repository
  assert #(found_root, branch, found, changed)
    == #(repo, Some("trunk"), Some(commit), Some(2))

  let assert Ok(preview) = folders.observe_preview(repo)
  assert preview.repository == inside.repository
  // JSON is data, so only Go and Python count, largest first.
  assert list.map(preview.languages, fn(language) { language.name })
    == ["Go", "Python"]
  let total =
    list.fold(preview.languages, 0.0, fn(sum, language) {
      sum +. language.share
    })
  assert float.loosely_equals(total, 1.0, 0.0001)
  // Inside a repository only tracked or changed paths show: the ignored
  // build/ stays out, the untracked src/new.go is there.
  assert list.map(preview.tree, fn(item) { item.name })
    == ["src", "data.json", "script.py"]
  let assert [src, _, script] = preview.tree
  assert src.changed == 2
  assert list.sort(
      list.map(src.children, fn(child) { #(child.name, child.changed) }),
      fn(a, b) { string.compare(a.0, b.0) },
    )
    == [#("main.go", 1), #("new.go", 1), #("util.go", 0)]
  assert script.changed == 0

  git(["checkout", "-q", "--detach"], repo)
  let assert Ok(detached) = folders.observe_preview(repo)
  let assert Some(Git(branch: None, ..)) = detached.repository
  Nil
}

pub fn an_unborn_git_repository_has_no_commit_test() -> Nil {
  let repo = scratch("unborn")
  git(["init", "-q", "-b", "main"], repo)
  write(repo <> "/draft.md", "# draft\n")
  let assert Ok(preview) = folders.observe_preview(repo)
  assert preview.repository
    == Some(Git(
      root: repo,
      branch: Some("main"),
      commit: None,
      changed: Some(1),
      touched: None,
    ))
}

pub fn a_colocated_jj_repository_wins_without_writing_an_operation_test() -> Nil {
  case contract.exec(local_run.run, "jj", ["--version"], "/", 30_000) {
    Error(_) -> Nil
    Ok(_) -> colocated_jj()
  }
}

fn colocated_jj() -> Nil {
  let root = scratch("jj")
  let repo = root <> "/colocated"
  let _ = contract.ensure_dir(repo)
  let jj = fn(args) {
    run("jj", list.append(args, ["--no-pager", "--color=never"]), repo)
  }
  jj(["git", "init", "--colocate"])
  write(repo <> "/lib/core.gleam", "pub fn main() { Nil }\n")
  jj(["commit", "-m", "one"])
  jj(["bookmark", "create", "main", "-r", "@-"])
  write(repo <> "/lib/more.gleam", "pub fn more() { Nil }\n")
  jj(["commit", "-m", "two"])
  write(repo <> "/lib/core.gleam", "pub fn main() { 1 }\n")
  jj(["status"])
  let change =
    string.trim(
      jj(["log", "-r", "@", "--no-graph", "-T", "change_id.shortest(4)"]),
    )
  // Not yet snapshotted, so jj does not know it and the tree leaves it out;
  // a browse that snapshotted would record an operation.
  write(repo <> "/lib/later.gleam", "pub fn later() { Nil }\n")
  let operations = fn() {
    jj([
      "op",
      "log",
      "--no-graph",
      "--ignore-working-copy",
      "-T",
      "id ++ \"\\n\"",
    ])
  }
  let before = operations()

  let assert Ok(listed) = folders.directory(root, False)
  let assert [entry] = listed.items
  assert entry.vcs == Some("jj")
  let assert Ok(inside) = folders.observe_preview(repo <> "/lib")
  let assert Some(Jj(
    root: found_root,
    change: found,
    bookmark:,
    changed:,
    touched:,
  )) = inside.repository
  assert #(found_root, found, bookmark, changed)
    == #(repo, Some(change), Some(Bookmark("main", 2)), Some(1))
  let assert Some(_) = touched

  let assert Ok(preview) = folders.observe_preview(repo)
  assert preview.repository == inside.repository
  assert list.map(preview.languages, fn(language) {
      #(language.name, language.share)
    })
    == [#("Gleam", 1.0)]
  let assert [lib] = preview.tree
  assert #(lib.name, lib.changed) == #("lib", 1)
  assert list.sort(
      list.map(lib.children, fn(child) { #(child.name, child.changed) }),
      fn(a, b) { string.compare(a.0, b.0) },
    )
    == [#("core.gleam", 1), #("more.gleam", 0)]
  assert operations() == before

  // A bookmark that moved on without @ still names @'s line of work, rather
  // than an older backup behind @.
  let log = fn(rev) {
    string.trim(jj(["log", "-r", rev, "--no-graph", "-T", "change_id"]))
  }
  let two = log("@-")
  let one = log("@--")
  jj(["bookmark", "create", "backup/old", "-r", one])
  jj(["new", two, "-m", "side"])
  jj(["bookmark", "set", "main", "-r", "@"])
  jj(["edit", change])
  let assert Ok(moved) = folders.observe_preview(repo)
  let assert Some(Jj(bookmark: Some(Bookmark("main", 1)), ..)) =
    moved.repository
  Nil
}

pub fn paths_expand_home_and_refuse_the_rest_test() -> Nil {
  let home = home()
  let assert Ok(listed) = folders.directory("~", False)
  assert #(listed.location, listed.home) == #(home, home)
  let assert Ok(slash) = folders.directory("~/", False)
  assert slash.location == home

  let root = scratch("paths")
  write(root <> "/file.txt", "x\n")
  list.each(
    [
      #("relative/dir", 400),
      #("~someone", 400),
      #("", 400),
      #(root <> "/missing", 404),
      #(root <> "/file.txt", 404),
    ],
    fn(case_) {
      let #(path, status) = case_
      let assert Error(#(listing, _)) = folders.directory(path, False)
      let assert Error(#(previewing, _)) = folders.observe_preview(path)
      assert #(path, listing, previewing) == #(path, status, status)
    },
  )
}

fn kind(item: TreeItem) -> String {
  case item.symlink, item.directory {
    True, _ -> "symlink"
    False, True -> "directory"
    False, False -> "file"
  }
}

fn home() -> String {
  let assert Some(found) = albedo_env.lookup("HOME")
  found
}

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic
