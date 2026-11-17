//// The typed operations over core's tables that the host injects into the
//// store. Core keeps the schema and migrations of the session, family,
//// transcript, mail, image, request, and transfer tables, and runs every
//// statement on them. The SDK modules that expose those reads and writes
//// (`sdk/sessions`, `sdk/family`, `sdk/history`, `sdk/search`, `sdk/mail`,
//// `sdk/images`, `sdk/request_history`, `sdk/transfer`) keep their checks
//// and logic, and reach the rows through these records.
////
//// The host builds one `Tables` and starts the store with it
//// (`store.start`), so every `storage.Storage` handle carries it. SDK code
//// reads it with `storage.core`, which extension code may not call (the
//// `albedo_extension_raw_store` lint rule): an extension uses the SDK
//// functions, which run the capability checks first.
////
//// Every operation takes the connection to run on, so the SDK function
//// that calls several of them in one snapshot or transaction keeps them in
//// it, and an error is the store's message as a `String`.

/// Every record of operations core injects.
pub type Tables {
  Tables
}
