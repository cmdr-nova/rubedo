//// Extension storage findings that existed before extensions declared
//// their tables and received a scoped `sdk/storage` handle. Both lists
//// only shrink: a module that stops importing `sdk/store`, or stops
//// naming an undeclared table, must lose its entry, and a new finding
//// is never added here. Moving every extension onto its handle empties
//// both lists. Regenerate them with
//// `albedo-lint --storage-baseline --project . > tools/lint/src/albedo_lint/storage_baseline.gleam`.

/// Extension modules that import `albedo/harness/sdk/store`.
pub const raw_store_imports: List(String) = []

/// `#(module path, table)`: tables a module's SQL names that its
/// extension does not declare.
pub const undeclared_tables: List(#(String, String)) = []
