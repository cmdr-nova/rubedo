import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_webhooks/deliveries/sql/delivery.sql
///   src/albedo_ext_webhooks/deliveries/sql/settle_after.sql
pub type DeliveryRow {
  DeliveryRow(
    id: String,
    hook: String,
    name: String,
    session: String,
    body: BitArray,
  )
}

fn delivery_row_decoder() -> decode.Decoder(DeliveryRow) {
  use id <- decode.field(0, decode.string)
  use hook <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use session <- decode.field(3, decode.string)
  use body <- decode.field(4, decode.bit_array)
  decode.success(DeliveryRow(id:, hook:, name:, session:, body:))
}

/// Generated from src/albedo_ext_webhooks/deliveries/sql/delivery.sql
pub fn delivery(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
) -> Result(List(DeliveryRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,hook,name,session,body FROM webhook_deliveries WHERE id=@id AND session=@session",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: delivery_row_decoder(),
  )
}

/// Generated from src/albedo_ext_webhooks/deliveries/sql/settle_after.sql
pub fn settle_after(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(DeliveryRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,hook,name,session,body FROM webhook_deliveries WHERE id=@id",
    on: db,
    with: [sqlight.text(id)],
    expecting: delivery_row_decoder(),
  )
}
