import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  extension.python_module(
    "direnv",
    "Load allowed .envrc files with direnv before run() jobs.",
    "direnv",
    "",
    ["run"],
  )
}
