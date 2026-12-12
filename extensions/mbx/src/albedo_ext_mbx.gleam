import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  extension.python_module(
    "mbx",
    "Share Cargo builds across checkouts with mbx.",
    "mbx",
    "For run() jobs, cargo runs through mbx when installed so checkouts can share compiled work. Pass env={\"ALBEDO_NO_MBX\": \"1\"} to use plain cargo.",
    ["run"],
  )
}
