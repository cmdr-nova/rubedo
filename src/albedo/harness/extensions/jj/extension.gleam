import albedo/harness/location
import albedo/harness/sdk/extension
import albedo/harness/worktree
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const quiet = [
  "--no-pager",
  "--color=never",
  "--config",
  "signing.behavior=drop",
]

const repo_suffix = "/.jj/repo"

pub fn extension() -> extension.Extension {
  extension.Extension(
    "jj",
    "Jujutsu workspaces as isolated worktrees.",
    [],
    [extension.WorktreePlugin(provider())],
    extension.no_initialise,
    tables: [],
    reads: [],
    uses: [],
  )
}

pub fn provider() -> worktree.Provider {
  worktree.Provider(
    kind: "jj",
    detect: detect,
    create: create,
    list: list_workspaces,
    remove: remove,
  )
}

fn detect(dir: String) -> Option(worktree.Repo) {
  let start = location.normalise_absolute_path(dir)
  use checkout <- option.map(
    worktree.find_checkout(start, fn(dir) {
      worktree.is_dir(worktree.join_path(dir, ".jj"))
    }),
  )
  worktree.Repo(
    kind: "jj",
    root: main_root(checkout),
    checkout: checkout,
    subdir: worktree.relative_subdir(checkout, start),
  )
}

fn main_root(checkout: String) -> String {
  let real =
    jj(["root", "--ignore-working-copy"], checkout, 5000)
    |> result.map(string.trim)
    |> result.unwrap(checkout)
  let jj_dir = worktree.join_path(real, ".jj")
  let entry = worktree.join_path(jj_dir, "repo")
  case worktree.is_file(entry) {
    False -> real
    True -> {
      let pointer =
        worktree.read_file(entry) |> result.unwrap("") |> string.trim
      let target = case pointer {
        "" -> ""
        "/" <> _ -> location.normalise_absolute_path(pointer)
        _ ->
          location.normalise_absolute_path(worktree.join_path(jj_dir, pointer))
      }
      worktree.strip_suffix(target, repo_suffix) |> option.unwrap(real)
    }
  }
}

fn jj(
  args: List(String),
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  let full = list.append(args, quiet)
  case worktree.exec("jj", full, cwd, timeout_ms) {
    Error(err) ->
      case string.contains(err, "working copy is stale") {
        True -> {
          let _ =
            worktree.exec(
              "jj",
              ["workspace", "update-stale", ..quiet],
              cwd,
              15_000,
            )
          worktree.exec("jj", full, cwd, timeout_ms)
        }
        False -> Error(err)
      }
    ok -> ok
  }
}

fn create(
  repo: worktree.Repo,
  spec: worktree.CreateSpec,
) -> Result(#(Option(String), Option(String)), String) {
  let base = ["workspace", "add", spec.path, "--name", spec.name]
  let args = case worktree.present(spec.revision) {
    Some(rev) -> list.append(base, ["-r", rev])
    None -> base
  }
  use _ <- result.try(jj(args, repo.checkout, 30_000))
  use _ <- result.try(case worktree.present(spec.branch) {
    Some(name) ->
      jj(["bookmark", "set", name, "-r", "@"], spec.path, 10_000)
      |> result.map_error(fn(reason) {
        let _ = jj(["workspace", "forget", spec.name], repo.checkout, 15_000)
        let _ = worktree.delete_tree(spec.path)
        reason
      })
      |> result.replace(Nil)
    None -> Ok(Nil)
  })
  let revision =
    jj(
      [
        "log",
        "-r",
        "@",
        "--no-graph",
        "-T",
        "change_id.shortest(8)",
        "--ignore-working-copy",
      ],
      spec.path,
      10_000,
    )
    |> option.from_result
  Ok(#(worktree.present(revision), worktree.present(spec.branch)))
}

fn list_workspaces(
  repo: worktree.Repo,
) -> Result(List(worktree.VcsEntry), String) {
  jj(
    [
      "workspace",
      "list",
      "-T",
      "name ++ \"\\t\" ++ target.change_id().shortest(8) ++ \"\\n\"",
      "--ignore-working-copy",
    ],
    repo.root,
    10_000,
  )
  |> result.map(fn(output) {
    string.split(output, "\n") |> list.filter_map(parse_workspace(repo, _))
  })
}

fn parse_workspace(
  repo: worktree.Repo,
  line: String,
) -> Result(worktree.VcsEntry, Nil) {
  case string.split(string.trim(line), "\t") {
    [name, change] if name != "" ->
      Ok(worktree.VcsEntry(
        name: name,
        path: case name {
          "default" -> Some(repo.root)
          _ ->
            jj(
              ["workspace", "root", "--name", name, "--ignore-working-copy"],
              repo.root,
              5000,
            )
            |> result.map(string.trim)
            |> option.from_result
            |> worktree.present
        },
        revision: worktree.present(Some(change)),
        branch: None,
      ))
    _ -> Error(Nil)
  }
}

fn remove(
  repo: worktree.Repo,
  name: String,
  path: String,
  force: Bool,
) -> Result(Nil, String) {
  use _ <- result.try(guard_changes(name, path, force))
  case jj(["workspace", "forget", name], repo.root, 15_000) {
    Error(reason) if !force -> Error(reason)
    _ -> Ok(Nil)
  }
}

/// jj snapshots the working copy on any command without --ignore-working-copy.
fn guard_changes(
  name: String,
  path: String,
  force: Bool,
) -> Result(Nil, String) {
  case worktree.is_dir(path), force {
    False, _ -> Ok(Nil)
    True, True -> {
      let _ = jj(["status"], path, 10_000)
      Ok(Nil)
    }
    True, False -> {
      use output <- result.try(jj(
        ["diff", "-r", "@", "--name-only"],
        path,
        10_000,
      ))
      case string.trim(output) {
        "" -> Ok(Nil)
        _ ->
          Error(
            "worktree '"
            <> name
            <> "' has uncommitted changes in @; commit or abandon them, or pass force=True",
          )
      }
    }
  }
}
