//// Registration of the models.dev catalogue and its settings.

import albedo/harness/extensions/models/catalogue
import albedo/harness/sdk/extension
import albedo/harness/sdk/settings
import albedo/harness/sdk/storage
import gleam/erlang/process
import gleam/option.{Some}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "models",
    "models.dev catalog of model context limits, modalities, and provider endpoints",
    [],
    [
      extension.SettingsPlugin(settings.declaration(catalogue.config_section())),
      extension.ModelsPlugin(extension.ModelCatalog(
        catalogue.lookup,
        fn(provider, endpoint, _) {
          extension.Local(catalogue.list(provider, endpoint))
        },
        Some(catalogue.reload),
      )),
      extension.KeyEnvironmentPlugin(catalogue.env_names),
    ],
    extension.storage_initialise(initialise),
    tables: [],
    reads: [],
    uses: [],
  )
}

fn initialise(_storage: storage.Storage) -> Result(Nil, String) {
  // Settings can wait on the home lock, so refresh outside the initializer ack.
  let _ = process.spawn_unlinked(catalogue.refresh)
  Ok(Nil)
}
