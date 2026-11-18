import albedo_ports
import albedo_sdk/helper_port
import albedo_sdk/host_resources
import gleam/dynamic
import gleam/erlang/process
import gleam/json

pub type Bot =
  helper_port.Helper

pub fn open(
  env: List(#(String, String)),
  on_line: fn(String) -> Nil,
) -> Result(Bot, String) {
  helper_port.open(
    host_resources.PythonScript("albedo_discord.py", "discord", env, [
      albedo_ports.Line(65_536),
    ]),
    on_line,
  )
}

pub fn pid(bot: Bot) -> process.Pid {
  helper_port.pid(bot)
}

pub fn call(
  bot: Bot,
  fields: List(#(String, json.Json)),
  timeout: Int,
) -> Result(dynamic.Dynamic, String) {
  helper_port.call(bot, fields, timeout)
}

pub fn close(bot: Bot) -> Nil {
  helper_port.close(bot)
}
