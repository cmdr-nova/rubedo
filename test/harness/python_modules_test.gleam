//// Every Python module an extension declares is a shipped plugin module.
//// Spares import the default extensions' modules before any session adopts
//// them (`selection.preload_modules`), so a declared name with no module
//// behind it fails every spare's startup, not only the sessions that enable
//// its extension.

import albedo/harness/extension/selection
import albedo/harness/extensions
import albedo/harness/kernel/base
import albedo/harness/sdk/extension
import albedo/harness/sdk/priv
import albedo_file
import gleam/list
import gleam/result

pub fn declared_modules_are_shipped_test() -> Nil {
  let config = extensions.declared()
  let missing =
    [base.contribution(), ..config.extensions]
    |> list.flat_map(extension.declared)
    |> list.flat_map(fn(value) { value.python_modules })
    |> list.append(selection.preload_modules(
      base.contribution(),
      config.extensions,
      config.default_enabled,
    ))
    |> list.unique
    |> list.filter(fn(name) { !shipped(name) })
  assert missing == []
}

fn shipped(name: String) -> Bool {
  albedo_file.read(priv.path(["python", "albedo_plugins", name <> ".py"]))
  |> result.lazy_or(fn() {
    albedo_file.read(
      priv.path(["python", "albedo_plugins", name, "__init__.py"]),
    )
  })
  |> result.is_ok
}
