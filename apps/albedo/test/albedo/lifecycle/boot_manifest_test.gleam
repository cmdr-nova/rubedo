//// The boot warm and the standby load the modules named in
//// priv/boot-modules.txt and priv/ready-modules.txt, which
//// test/manual/record_boot_modules.py records. A module renamed or removed
//// since is skipped with a log line at every boot, so a stale manifest goes
//// unnoticed. Every module the build has is on this VM's code path.

import albedo_file
import albedo_sdk/priv
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/string

@external(erlang, "code", "which")
fn which(module: Atom) -> Dynamic

pub fn the_boot_manifests_name_only_modules_that_exist_test() -> Nil {
  list.each(["boot-modules.txt", "ready-modules.txt"], fn(name) {
    let assert Ok(bytes) = albedo_file.read(priv.path([name]))
    let assert Ok(text) = bit_array.to_string(bytes)
    let missing =
      string.split(text, "\n")
      |> list.filter(fn(line) { line != "" })
      |> list.filter(fn(module) {
        which(atom.create(module))
        == atom.to_dynamic(atom.create("non_existing"))
      })
    assert missing == [] as { "priv/" <> name <> " names missing modules" }
  })
}
