//// The discord extension's top module. It exports the constructors the
//// extension registry (`albedo/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_discord/extension as discord
import albedo_ext_discord/manager
import albedo_ext_discord/memory
import albedo_sdk/extension
import gleam/option.{type Option}
import sqlight

pub fn extension() -> extension.Extension {
  discord.extension()
}

pub fn with_memory(
  gateway: manager.Manager,
  capture: memory.Capture,
  wake: fn(String) -> Nil,
) -> extension.Extension {
  discord.with_memory(gateway, capture, wake)
}

pub fn memory_manager() -> manager.Manager {
  manager.new()
}

pub fn memory_attachment(
  conn: sqlight.Connection,
  session: String,
) -> Result(#(Option(String), String), String) {
  memory.attachment(conn, session)
}

pub fn memory_reply(
  gateway: manager.Manager,
  session: String,
  bot: String,
  channel: String,
  message: String,
  answer: String,
) -> Result(Nil, String) {
  manager.memory_reply(gateway, session, bot, channel, message, answer)
}

pub fn memory_allowed(
  conn: sqlight.Connection,
  session: String,
  bot: String,
  channel: String,
  author: String,
  message: String,
) -> Result(Bool, String) {
  memory.allowed(conn, session, bot, channel, author, message)
}
