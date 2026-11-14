//// Dependencies captured from the active composition for one kernel's RPC routes.

import albedo/daemon/store
import albedo/harness/sdk/follow
import albedo/harness/sdk/imagegen
import albedo/harness/sdk/web_search
import albedo/harness/worktree
import gleam/dynamic.{type Dynamic}
import gleam/json.{type Json}
import gleam/option.{type Option}

pub type Context {
  Context(
    store: store.Store,
    session: String,
    workspace: String,
    searches: List(web_search.Provider),
    worktrees: List(worktree.Provider),
    imagegens: List(imagegen.Provider),
    /// Every declared extension's followers, quarantined ones included, for
    /// routes that change what they follow, such as removing a worktree.
    followers: List(follow.Follower),
    /// Publish progress for this session without starting a turn.
    progress: fn(String) -> Nil,
    /// Read bounded shell output belonging to this session.
    read_shell_output: fn(String, Int, Int) ->
      Result(#(String, Option(Int)), String),
  )
}

pub type Route =
  #(String, fn(Context, String, Dynamic) -> Result(Json, #(String, String)))
