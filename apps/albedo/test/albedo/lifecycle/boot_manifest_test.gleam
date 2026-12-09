import albedo/lifecycle/boot_manifest
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/string

@external(erlang, "code", "which")
fn which(module: Atom) -> Dynamic

pub fn the_boot_manifests_name_only_modules_that_exist_test() -> Nil {
  let missing =
    list.append(boot_manifest.ready(), boot_manifest.warm())
    |> list.filter(fn(module) {
      which(module) == atom.to_dynamic(atom.create("non_existing"))
    })
    |> list.map(atom.to_string)
  assert missing == []
    as { "boot manifest names missing modules: " <> string.inspect(missing) }
}
