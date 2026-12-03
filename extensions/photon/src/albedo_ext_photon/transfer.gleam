import albedo_sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("photon", [], [
    Excluded(
      "photon_checkpoints",
      "The checkpoint belongs to this daemon's configured Photon connection. A new pairing starts at the current head.",
    ),
    Excluded(
      "photon_pending_reads",
      "Read receipts belong to the source daemon's paired chat.",
    ),
    Excluded(
      "photon_messages",
      "Message GUIDs authorize replies on the source daemon's pairing.",
    ),
    Excluded(
      "photon_outbox",
      "Queued replies belong to the source daemon's configured Photon pairing.",
    ),
    Excluded(
      "photon_reactions",
      "Tapback reservations belong to the source daemon that submitted them.",
    ),
    Excluded(
      "photon_replies",
      "Reply reservations and provider receipts belong to the source daemon that submitted each send.",
    ),
    Excluded(
      "photon_pairing",
      "The pairing generation orders this daemon's own photon.json changes.",
    ),
    Excluded(
      "photon_sends",
      "Outbound send reservations and provider receipts belong to the source daemon that submitted each send.",
    ),
  ])
}
