//// The host's services over workspace locations (`sdk/location`): whether
//// a workspace can be worked in, whether its folder exists, and how ssh
//// config labels a remote one's host. A remote workspace is asked on its
//// host through core's `ssh`. Extensions reach these through the `hosts`
//// capability `capability` builds.

import albedo/harness/local_run
import albedo/harness/sdk/hosts
import albedo/harness/sdk/local_command
import albedo/harness/sdk/location.{
  type Failure, type Location, Invalid, Local, Remote, Unavailable,
}
import albedo/harness/ssh
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The `hosts` capability: probes, folder checks, and workspace resolution
/// on the hosts workspaces live on.
pub fn capability() -> hosts.Hosts {
  hosts.Hosts(observe: ssh.observe, exists:, workspace:)
}

/// A workspace a session can be created in or moved to: an existing absolute
/// local directory, or a remote location. A remote `~` is resolved against
/// that host's home, which connects to it (bounded); an absolute remote path
/// is taken as it is.
pub fn workspace(text: String) -> Result(Location, Failure) {
  use text <- result.try(remote_home(text))
  use at <- result.try(location.parse(text) |> result.map_error(Invalid))
  case at {
    Local(path) ->
      case is_directory(path) {
        True -> Ok(at)
        False ->
          Error(Invalid("workspace must be an existing absolute directory"))
      }
    Remote(..) -> Ok(at)
  }
}

/// `host:~/x` with the host's home in place of `~`; anything else as it is.
fn remote_home(text: String) -> Result(String, Failure) {
  case text, string.split_once(text, ":~") {
    "/" <> _, _ | "~" <> _, _ | _, Error(_) -> Ok(text)
    _, Ok(#(head, rest)) ->
      case string.contains(head, "/"), rest {
        True, _ -> Ok(text)
        False, "" | False, "/" <> _ -> {
          // Parse the head with a placeholder path, so a malformed host is
          // refused before anything connects to it.
          use at <- result.try(
            location.parse(head <> ":/") |> result.map_error(Invalid),
          )
          use target <- result.try(
            location.ssh_target(at)
            |> result.replace_error(Invalid("not a remote host")),
          )
          use home <- result.try(
            ssh.home(target) |> result.map_error(Unavailable),
          )
          Ok(head <> ":" <> home <> rest)
        }
        False, _ ->
          Error(Invalid("only ~ and ~/path can be resolved on a remote host"))
      }
  }
}

/// How a client shows the host, with the user ssh config picks for it.
pub fn label(at: Location) -> Option(String) {
  location.label(at, ssh_user)
}

/// The session info wire, labelled as `label` does.
pub fn to_json(at: Location) -> Json {
  location.to_json(at, ssh_user)
}

fn is_directory(path: String) -> Bool {
  pathtype(path) == atom.create("absolute") && is_dir(path)
}

/// The user `ssh -G` resolves for `host`, for host labels. It is kept in a
/// persistent term for the daemon's life, a miss included: there are a
/// handful of hosts, ssh config rarely changes, and a label is cosmetic, so
/// it never pays to ask again.
fn ssh_user(host: String) -> Result(String, Nil) {
  let key = LocationSshUser(host)
  case cached_user(key, None) {
    Some(user) -> user
    None -> {
      let user = configured_user(host)
      let _ = cache_user(key, Some(user))
      user
    }
  }
}

fn configured_user(host: String) -> Result(String, Nil) {
  case
    local_run.run(local_command.Command(
      program: "ssh",
      args: ["-G", host],
      cwd: "/",
      timeout_ms: 2000,
      merge_stderr: False,
      cap: 8_388_608,
    ))
  {
    Ok(local_command.Exited(0, output)) ->
      output
      |> string.split("\n")
      |> list.find_map(fn(line) {
        case line {
          "user " <> user -> Ok(string.trim(user))
          _ -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

type CachedUser {
  LocationSshUser(host: String)
}

@external(erlang, "persistent_term", "get")
fn cached_user(
  key: CachedUser,
  default: Option(Result(String, Nil)),
) -> Option(Result(String, Nil))

@external(erlang, "persistent_term", "put")
fn cache_user(key: CachedUser, value: Option(Result(String, Nil))) -> atom.Atom

@external(erlang, "filename", "pathtype")
fn pathtype(path: String) -> atom.Atom

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

/// Whether a workspace's folder exists. A remote one is asked on its host
/// over the shared ControlMaster; a host not ready within `wait_ms` answers
/// why instead (0 takes only a recent probe, starting one in the background),
/// so an unreachable folder never reads as a missing one.
pub fn exists(
  workspace: Location,
  wait_ms: Int,
) -> Result(Bool, hosts.Failure) {
  case workspace, location.ssh_target(workspace) {
    Local(path), _ -> Ok(directory_exists(path))
    Remote(path:, ..), Ok(target) -> {
      use host <- result.try(case wait_ms {
        0 -> ssh.known(target)
        _ -> ssh.ready(target, wait_ms)
      })
      let request =
        json.object([
          #("route", json.string("exists")),
          #("dir", json.string(path)),
        ])
      ssh.gather(host, request, hosts.exists_ms)
      |> result.try(fn(answer) {
        json.parse(
          answer,
          decode.field("directory", decode.bool, decode.success),
        )
        |> result.replace_error("the gather on " <> target <> " answered badly")
      })
      |> result.map_error(hosts.Unreachable)
    }
    Remote(..), Error(Nil) -> Error(hosts.Unreachable("not a host"))
  }
}

// Observation accepts the Location value as supplied, including relative local
// paths. workspace() separately enforces the absolute-path creation contract.
@external(erlang, "filelib", "is_dir")
fn directory_exists(path: String) -> Bool
