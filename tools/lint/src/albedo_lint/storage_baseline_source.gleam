//// Writes the source of `albedo_lint/storage_baseline` from the current
//// extension sources: every module that imports `sdk/store`, and every
//// table each module's SQL names without its extension declaring it.

import albedo_lint/index
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/table_ownership
import glance
import gleam/dict
import gleam/list
import gleam/string

pub fn generate(root: String) -> String {
  let indexed = index.build(root)
  let modules =
    dict.to_list(indexed.paths)
    |> list.flat_map(fn(entry) {
      let #(source, paths) = entry
      case glance.module(source) {
        Ok(module) ->
          list.filter_map(paths, fn(path) {
            case string.starts_with(path, "src/"), index.extension_of(path) {
              True, Ok(extension) -> Ok(#(path, extension, module, source))
              _, _ -> Error(Nil)
            }
          })
        Error(_) -> []
      }
    })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let imports =
    list.filter_map(modules, fn(item) {
      case extension_raw_store.raw_imports(item.2) {
        [] -> Error(Nil)
        _ -> Ok(item.0)
      }
    })
  let tables =
    list.flat_map(modules, fn(item) {
      let #(path, extension, module, source) = item
      table_ownership.undeclared(indexed, extension, module, source)
      |> list.map(fn(reference) { reference.table })
      |> list.unique
      |> list.sort(string.compare)
      |> list.map(fn(table) { #(path, table) })
    })
  string.concat([
    "//// Extension storage findings that existed before extensions declared\n",
    "//// their tables and received a scoped `sdk/storage` handle. Both lists\n",
    "//// only shrink: a module that stops importing `sdk/store`, or stops\n",
    "//// naming an undeclared table, must lose its entry, and a new finding\n",
    "//// is never added here. Moving every extension onto its handle empties\n",
    "//// both lists. Regenerate them with\n",
    "//// `albedo-lint --storage-baseline --project . > tools/lint/src/albedo_lint/storage_baseline.gleam`.\n\n",
    "/// Extension modules that import `albedo/harness/sdk/store`.\n",
    "pub const raw_store_imports: List(String) = [\n",
    string.concat(list.map(imports, fn(path) { "  \"" <> path <> "\",\n" })),
    "]\n\n",
    "/// `#(module path, table)`: tables a module's SQL names that its\n",
    "/// extension does not declare.\n",
    "pub const undeclared_tables: List(#(String, String)) = [\n",
    string.concat(
      list.map(tables, fn(entry) {
        "  #(\"" <> entry.0 <> "\", \"" <> entry.1 <> "\"),\n"
      }),
    ),
    "]",
  ])
}
