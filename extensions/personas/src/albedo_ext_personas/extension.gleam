import albedo_ext_personas/generated/sql/ledger_sql
import albedo_ext_personas/ledger
import albedo_ext_personas/service
import albedo_ext_personas/transfer
import albedo_sdk/extension
import albedo_sdk/service as http_service

pub fn extension() -> extension.Extension {
  extension.Extension(
    "personas",
    "Explicitly imported immutable agent personas.",
    [],
    [
      extension.TransferPlugin(transfer.adapter()),
      extension.PersonaCatalogPlugin(ledger.reader),
      extension.ServicePlugin(http_service.json(1_200_000, service.dispatch)),
    ],
    extension.schema_initialise(ledger_sql.initialise_schema),
    tables: ledger.tables,
    uses: [],
  )
}
