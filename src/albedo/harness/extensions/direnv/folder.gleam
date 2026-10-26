//// A workspace's .envrc as direnv sees it, and what the person chose for it.
//// The choice is kept per workspace in `direnv_folders`; the file and whether
//// direnv trusts its current content always come from direnv itself.

import albedo/daemon/store
import albedo/harness/location
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub type Choice {
  Load
  Ignore
}

pub type Folder {
  Folder(
    workspace: String,
    /// The direnv the daemon and the kernel run; None when there is none.
    direnv: Option(String),
    /// The file direnv loads for the workspace, found in it or above it.
    envrc: Option(String),
    /// Whether direnv trusts the file's current content (`direnv allow`).
    allowed: Bool,
    choice: Option(Choice),
    /// Why there is nothing to load here, for a person to read.
    problem: Option(String),
  )
}

pub fn initialise(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.exec(
      db,
      "CREATE TABLE IF NOT EXISTS direnv_folders(workspace TEXT PRIMARY KEY,choice TEXT NOT NULL CHECK(choice IN ('load','ignore')));",
    )
  })
}

pub fn choice(ledger: store.Store, workspace: String) -> Option(Choice) {
  store.read(
    ledger,
    "SELECT choice FROM direnv_folders WHERE workspace=?",
    [sqlight.text(workspace)],
    decode.at([0], decode.string),
  )
  |> result.unwrap([])
  |> list.first
  |> result.try(parse_choice)
  |> option.from_result
}

pub fn choose(
  ledger: store.Store,
  workspace: String,
  choice: Choice,
) -> Result(Nil, String) {
  store.write(
    ledger,
    "INSERT INTO direnv_folders(workspace,choice) VALUES(?,?) ON CONFLICT(workspace) DO UPDATE SET choice=excluded.choice",
    [sqlight.text(workspace), sqlight.text(choice_name(choice))],
  )
}

pub fn parse_choice(text: String) -> Result(Choice, Nil) {
  case text {
    "load" -> Ok(Load)
    "ignore" -> Ok(Ignore)
    _ -> Error(Nil)
  }
}

pub fn choice_name(choice: Choice) -> String {
  case choice {
    Load -> "load"
    Ignore -> "ignore"
  }
}

/// The local directory a workspace names; None for a remote one.
pub fn directory(workspace: String) -> Option(String) {
  case location.parse(workspace) {
    Ok(location.Local(path)) -> Some(path)
    _ -> None
  }
}

/// Runs `direnv status` in the workspace (a few milliseconds), so call it when
/// a person looks, not per turn.
pub fn observe(ledger: store.Store, workspace: String) -> Folder {
  let direnv = executable()
  let empty =
    Folder(workspace, direnv, None, False, choice(ledger, workspace), None)
  case found(workspace, direnv) {
    Ok(#(envrc, allowed)) ->
      Folder(..empty, envrc: Some(envrc), allowed: allowed)
    Error(problem) -> Folder(..empty, problem: Some(problem))
  }
}

/// The file direnv loads for the workspace and whether it trusts it, or why
/// there is none.
fn found(
  workspace: String,
  direnv: Option(String),
) -> Result(#(String, Bool), String) {
  use path <- result.try(option.to_result(
    directory(workspace),
    "direnv runs only for folders on this machine",
  ))
  use direnv <- result.try(option.to_result(
    direnv,
    "direnv is not installed (not on the daemon's PATH)",
  ))
  use output <- result.try(status(direnv, path))
  case json.parse(output, found_rc()) {
    Ok(Some(#(envrc, allowed))) -> Ok(#(envrc, allowed == 0))
    Ok(None) -> Error("no .envrc in this folder or above it")
    Error(_) ->
      Error(
        "direnv status --json gave no answer; direnv 2.33 or later reads it",
      )
  }
}

/// Whether a client should ask the person now: nothing chosen yet, or the
/// file changed since they let it load, so direnv blocks it again.
pub fn ask(folder: Folder) -> Bool {
  case folder.envrc, folder.choice {
    None, _ -> False
    Some(_), None -> True
    Some(_), Some(Load) -> !folder.allowed
    Some(_), Some(Ignore) -> False
  }
}

/// Lets direnv load the folder's .envrc as it is now.
pub fn allow(folder: Folder) -> Result(Nil, String) {
  case folder.direnv, folder.envrc {
    Some(direnv), Some(envrc) -> allow_file(direnv, envrc)
    _, _ -> Error(option.unwrap(folder.problem, "no .envrc to load"))
  }
}

/// `state.foundRC` of `direnv status --json`: the file and direnv's trust in
/// it (0 allowed, 1 not yet, 2 denied), or None when there is no file.
fn found_rc() -> decode.Decoder(Option(#(String, Int))) {
  decode.at(
    ["state", "foundRC"],
    decode.optional({
      use path <- decode.field("path", decode.string)
      use allowed <- decode.field("allowed", decode.int)
      decode.success(#(path, allowed))
    }),
  )
}

@external(erlang, "albedo_direnv", "executable")
pub fn executable() -> Option(String)

@external(erlang, "albedo_direnv", "status")
fn status(direnv: String, directory: String) -> Result(String, String)

@external(erlang, "albedo_direnv", "allow")
fn allow_file(direnv: String, envrc: String) -> Result(Nil, String)
