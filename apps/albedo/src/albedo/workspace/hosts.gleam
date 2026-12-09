//// Known SSH targets from session workspaces and SSH configuration.
//// Discovery reads cached configuration and never probes a host.

import albedo/workspace/ssh
import albedo_sdk/location
import gleam/list
import gleam/result

pub fn targets(cwds: List(String)) -> List(String) {
  let recent =
    list.filter_map(cwds, fn(cwd) {
      use at <- result.try(location.parse(cwd) |> result.replace_error(Nil))
      location.ssh_target(at)
    })
  list.unique(list.append(recent, ssh.config_hosts()))
}
