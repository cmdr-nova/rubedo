//// The conversation an external agent holds for a session. An agent keeps a
//// conversation under its own id, and reaches albedo's python tool at an
//// address that ends in a token, so both are kept to pick the conversation
//// up again after the agent's process, or the daemon, restarts.

import albedo/generated/sql/storage/agent_conversations_sql
import albedo_sdk/store
import gleam/list
import gleam/option.{type Option}
import gleam/result

pub type Conversation {
  Conversation(
    /// The saved profile whose agent holds it.
    profile: String,
    /// The agent's own id for it.
    id: String,
    /// What its MCP address names it by (`acp_client/bridge`).
    token: String,
  )
}

/// The conversation `session`'s agent last opened, if any.
pub fn load(
  ledger: store.Store,
  session: String,
) -> Result(Option(Conversation), String) {
  use rows <- result.map(
    store.reading(ledger, agent_conversations_sql.load(_, session)),
  )
  list.first(rows)
  |> option.from_result
  |> option.map(fn(row) {
    Conversation(row.profile, row.conversation, row.token)
  })
}

/// Records `conversation` as `session`'s, in place of any other.
pub fn save(
  ledger: store.Store,
  session: String,
  conversation: Conversation,
) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    agent_conversations_sql.save(
      db:,
      session:,
      profile: conversation.profile,
      conversation: conversation.id,
      token: conversation.token,
    )
  })
}

/// Drops `session`'s conversation, so its next agent turn opens a new one.
pub fn forget(ledger: store.Store, session: String) -> Result(Nil, String) {
  store.query(ledger, agent_conversations_sql.forget(_, session))
}
