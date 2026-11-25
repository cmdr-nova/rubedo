//// runs worktree detection against real jj and git repos. a stub provider
//// can't catch a mismatch with what they really write (.jj/repo, --git-common-dir, porcelain).

import albedo/storage/core_store
import albedo/support/store_fixture
import albedo/workspace/local_run
import albedo/workspace/worktree
import albedo_ext_git/extension as git
import albedo_ext_jj/extension as jj
import albedo_ext_work/extension as work_extension
import albedo_ext_work/generated/sql/ledger_sql
import albedo_ext_work/ledger as work
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree as contract
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// The work ledger's follower, as an installed work extension supplies it.
fn followers() -> List(follow.Follower) {
  extension.followers([work_extension.extension()])
}

fn new_ledger() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) =
    storage.query(
      storage.new(ledger, "work", work.tables),
      ledger_sql.initialise_schema,
    )
  ledger
}

fn run(program: String, args: List(String), cwd: String) -> String {
  let assert Ok(output) =
    contract.exec(local_run.run, program, args, cwd, 30_000)
  output
}

fn scratch(name: String) -> String {
  let dir = contract.join_path(settings.home(), "vcs-" <> name)
  let _ = contract.delete_tree(dir)
  let assert Ok(Nil) = contract.ensure_dir(dir)
  dir
}

fn populate(repo: String) -> Nil {
  let nested = contract.join_path(repo, "sub")
  run("mkdir", ["-p", nested], repo)
  run("touch", [contract.join_path(nested, "keep")], repo)
  Nil
}

fn git_repo(name: String) -> String {
  let repo = scratch(name)
  populate(repo)
  run("git", ["init", "-q", "-b", "main"], repo)
  run("git", ["add", "."], repo)
  run(
    "git",
    ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x"],
    repo,
  )
  repo
}

fn jj_repo(name: String) -> String {
  let repo = scratch(name)
  populate(repo)
  run("jj", ["git", "init", "--no-pager", "--color=never"], repo)
  run("jj", ["commit", "-m", "x", "--no-pager", "--color=never"], repo)
  repo
}

fn lifecycle(provider: contract.Provider, repo: String, branch: String) -> Nil {
  let providers = [provider]
  let ledger = new_ledger()
  let sub = contract.join_path(repo, "sub")

  let assert Ok(first) =
    worktree.create(
      storage.host(ledger),
      providers,
      [],
      sub,
      Some("one"),
      None,
      Some(branch),
      None,
      None,
    )
  assert first.kind == provider.kind
  let root = first.repo
  assert first.path == worktree.worktree_path(root, "one")
  assert first.workspace == contract.join_path(first.path, "sub")
  assert first.exists
  assert contract.is_dir(first.workspace)
  assert first.branch == Some(branch)

  let assert Some(found) = provider.detect(local_run.run, first.workspace)
  assert found.root == first.repo
  assert found.checkout == first.path
  assert found.subdir == "sub"

  let assert Ok(second) =
    worktree.create(
      storage.host(ledger),
      providers,
      [],
      first.workspace,
      Some("two"),
      None,
      None,
      None,
      None,
    )
  assert second.repo == root
  assert second.path == worktree.worktree_path(root, "two")
  assert second.origin == first.origin
  assert second.origin == contract.join_path(repo, "sub")
  assert !string.starts_with(second.path, first.path <> "/")

  let assert Ok(listed) =
    worktree.list(storage.host(ledger), providers, repo, None, False)
  let names = list.map(listed, fn(wt) { wt.name })
  assert list.contains(names, "one")
  assert list.contains(names, "two")

  let assert Ok(got) =
    worktree.get(storage.host(ledger), providers, repo, "one")
  assert got.id == first.id

  run("touch", [contract.join_path(first.workspace, "dirty")], first.path)
  let assert Error(_) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "one",
      False,
    )
  assert contract.is_dir(first.path)
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "one",
      True,
    )
  assert !contract.is_dir(first.path)
  let assert Ok(after) =
    worktree.list(storage.host(ledger), providers, repo, None, False)
  let remaining = list.map(after, fn(wt) { wt.name })
  assert !list.contains(remaining, "one")
  assert list.contains(remaining, "two")
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "two",
      True,
    )
  assert !contract.is_dir(second.path)
  Nil
}

pub fn git_worktrees_are_siblings_with_a_canonical_root_test() -> Nil {
  lifecycle(git.provider(), git_repo("git-lifecycle"), "feat-one")
}

fn with_jj(f: fn() -> Nil) -> Nil {
  case contract.exec(local_run.run, "jj", ["--version"], ".", 5000) {
    Ok(_) -> f()
    Error(_) -> Nil
  }
}

pub fn jj_workspaces_are_siblings_with_a_canonical_root_test() -> Nil {
  with_jj(fn() { lifecycle(jj.provider(), jj_repo("jj-lifecycle"), "feat-one") })
}

pub fn a_colocated_repo_is_seen_by_both_providers_test() -> Nil {
  with_jj(fn() {
    let repo = scratch("colocated")
    populate(repo)
    run("git", ["init", "-q", "-b", "main"], repo)
    run(
      "jj",
      ["git", "init", "--colocate", "--no-pager", "--color=never"],
      repo,
    )
    let nested = contract.join_path(repo, "sub")
    let assert Some(from_jj) = jj.provider().detect(local_run.run, nested)
    let assert Some(from_git) = git.provider().detect(local_run.run, nested)
    assert from_jj.root == from_git.root
    assert from_jj.subdir == "sub"
    assert from_git.subdir == "sub"
  })
}

pub fn a_plain_directory_is_not_a_repository_test() -> Nil {
  let dir = scratch("plain")
  assert jj.provider().detect(local_run.run, dir) == None
  assert git.provider().detect(local_run.run, dir) == None
}

fn home_link(name: String) -> String {
  let link = contract.join_path(settings.home(), "link-" <> name)
  run("rm", ["-rf", link], settings.home())
  link
}

pub fn origin_keeps_the_symlinked_spelling_test() -> Nil {
  let repo = git_repo("symlink-real")
  let link = home_link("symlink")
  run("ln", ["-s", repo, link], settings.home())
  let ledger = new_ledger()
  let assert Ok(wt) =
    worktree.create(
      storage.host(ledger),
      [git.provider()],
      [],
      link,
      Some("linked"),
      None,
      None,
      None,
      None,
    )
  assert wt.origin == link
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      [git.provider()],
      followers(),
      repo,
      "linked",
      True,
    )
  Nil
}

pub fn git_remove_protects_detached_commits_test() -> Nil {
  let repo = git_repo("detached")
  let providers = [git.provider()]
  let ledger = new_ledger()
  let assert Ok(wt) =
    worktree.create(
      storage.host(ledger),
      providers,
      [],
      repo,
      Some("det"),
      None,
      None,
      None,
      None,
    )
  run(
    "git",
    [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-q",
      "--allow-empty",
      "-m",
      "lonely",
    ],
    wt.path,
  )
  let assert Error(_) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "det",
      False,
    )
  assert contract.is_dir(wt.path)
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "det",
      True,
    )
  assert !contract.is_dir(wt.path)
  Nil
}

pub fn an_agent_worktree_accepts_a_free_form_peer_name_test() -> Nil {
  let repo = git_repo("peer-name")
  let providers = [git.provider()]
  let ledger = new_ledger()
  let assert Ok(wt) =
    worktree.create_for_agent(
      storage.host(ledger),
      providers,
      [],
      repo,
      "My Peer.1",
      "tester",
    )
  assert wt.name == "my-peer-1"
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "my-peer-1",
      True,
    )
  let assert Ok(dotted) =
    worktree.create_for_agent(
      storage.host(ledger),
      providers,
      [],
      repo,
      ".My Peer.1",
      "tester",
    )
  assert dotted.name == "my-peer-1"
  assert worktree.sanitize_slug("...") == "repo"
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "my-peer-1",
      True,
    )
  Nil
}
