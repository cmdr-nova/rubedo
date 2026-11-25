import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_webhooks/settlement/sql/settle_all.sql
///   src/albedo_ext_webhooks/settlement/sql/settle_session.sql
pub type SettlementRow {
  SettlementRow(id: String, hook: String, received_at: String, waiting: Int)
}

fn settlement_row_decoder() -> decode.Decoder(SettlementRow) {
  use id <- decode.field(0, decode.string)
  use hook <- decode.field(1, decode.string)
  use received_at <- decode.field(2, decode.string)
  use waiting <- decode.field(3, decode.int)
  decode.success(SettlementRow(id:, hook:, received_at:, waiting:))
}

/// Generated from src/albedo_ext_webhooks/settlement/sql/settle_all.sql
pub fn settle_all(
  db db: sqlight.Connection,
  received received: String,
  id id: String,
  limit limit: Int,
) -> Result(List(SettlementRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,hook AS hook,received_at AS received_at,CAST(delivered_at IS NULL AS INTEGER) AS waiting FROM webhook_deliveries WHERE (received_at,id)>(@received,@id) ORDER BY received_at,id LIMIT @limit",
    on: db,
    with: [sqlight.text(received), sqlight.text(id), sqlight.int(limit)],
    expecting: settlement_row_decoder(),
  )
}

/// Generated from src/albedo_ext_webhooks/settlement/sql/settle_session.sql
pub fn settle_session(
  db db: sqlight.Connection,
  session session: String,
  received received: String,
  id id: String,
  limit limit: Int,
) -> Result(List(SettlementRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,hook AS hook,received_at AS received_at,CAST(delivered_at IS NULL AS INTEGER) AS waiting FROM webhook_deliveries WHERE session=@session AND (received_at,id)>(@received,@id) ORDER BY received_at,id LIMIT @limit",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(received),
      sqlight.text(id),
      sqlight.int(limit),
    ],
    expecting: settlement_row_decoder(),
  )
}
