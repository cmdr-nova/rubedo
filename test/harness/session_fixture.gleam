//// Native session facts needed by a component runtime's composition capture.

import albedo/harness/sdk/family
import albedo/harness/sdk/session_info

import albedo/daemon/conversation
import albedo/harness/runtime
import albedo/harness/sdk/storage
import albedo/openai_api/types
import gleam/option.{None}

pub fn initialise(host: runtime.Runtime) -> Nil {
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(storage.host(ledger))
  Nil
}

pub fn create(host: runtime.Runtime, id: String, workspace: String) -> Nil {
  let ledger = runtime.ledger(host)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        "component session",
        workspace,
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
      ),
    )
  Nil
}
