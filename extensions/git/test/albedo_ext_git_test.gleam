import albedo_ext_git/extension
import albedo_sdk/local_command
import albedo_sdk/worktree
import gleam/option.{Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn worktree_list_preserves_branch_name_test() -> Nil {
  let provider = extension.provider()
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
    provider.list(run, worktree.Repo("git", "/repo", "/repo", ""))
  assert entry.branch == Some("topic/refs/heads/example")
}
