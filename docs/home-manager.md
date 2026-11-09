# Manage albedo with home-manager

Add albedo to your flake inputs, then import its home-manager module:

```nix
{
	imports = [ inputs.albedo.homeModules.default ];
	programs.albedo.enable = true;
	services.albedo.enable = true;
}
```

`programs.albedo.enable` adds the client package to your profile.
`services.albedo.enable` declares `albedo.service` on Linux or the
`systems.albedo.daemon` login agent on macOS.
The enables are independent. A service alone does not add the client to PATH.

`programs.albedo.package` defaults to this flake's joined `albedo` package.
`services.albedo.package` defaults to `programs.albedo.package`. To choose a
separate daemon package, set `services.albedo.package`. That package must provide
`bin/albedo daemon --serve`, including its daemon runtime. No package metadata
is required. Ambient `ALBEDO_DAEMON` overrides can still affect packaged startup.

The service uses `${home.homeDirectory}/.albedo`. Set `home.homeDirectory` to
exactly the value of `$HOME`, without a trailing slash. Equivalent symlinked
paths still fail the daemon-home identity check. On Linux, the CLI's
`XDG_CONFIG_HOME` must match home-manager's `xdg.configHome`. If unset, the CLI
uses `$HOME/.config`. Setting
`ALBEDO_HOME` for the CLI selects a different daemon home and service name. It
does not change this module's `${home.homeDirectory}/.albedo` declaration.
The module creates a missing daemon directory with mode 0700, preserves an
existing directory, and keeps data when you disable the service.

## Declare global settings

Set `services.albedo.settings` to native JSON objects for your global settings:

```nix
{
	services.albedo = {
		enable = true;
		settings = {
			config.active = "local";
			config.providers.local = {
				extension = "openai";
				baseUrl = "http://127.0.0.1:8000/v1";
				protocol = "chat_completions";
				model = "your-served-model";
			};
			extensions.enabled.mcp = true;
			extensions.subagents.maxOpenChildren = 8;
			capabilities.global.skills."example-skill" = false;
			picker.thinking = true;
		};
	};
}
```

| Key | File under `${home.homeDirectory}/.albedo` | Native fields |
| --- | --- | --- |
| `config` | `config.json` | `active`, `providers.<name>.baseUrl`, `model`, `protocol` |
| `extensions` | `extensions.json` | `enabled`, `subagents`, `mcp.servers`, extension sections |
| `capabilities` | `capabilities.json` | `global.skills`, `global.instructions`, `global.mcp` |
| `picker` | `picker.json` | `thinking`, `tools`, global UI preferences |

These native keys differ from the HTTP API. Session preferences stay in SQLite.
The option checks JSON types, not Albedo's schema, so Albedo can still reject a
valid JSON value when it reads the file. All declared values enter the
world-readable Nix store. Keep credentials in Albedo's credential store.

Declared nested values win, undeclared keys survive, and arrays replace existing
arrays. Removing a declared key keeps its last stored value. An empty document or
a disabled service stops managing the file and leaves it in place. New files use
mode 0600. Existing files keep their modes, even permissive ones.

### Activate with the daemon stopped

Activation merges into files the daemon also writes, and it does not stop the
daemon itself. A running daemon can overwrite the merge, including by replaying
its settings journal. To apply settings reliably:

1. Stop the daemon with `albedo daemon --stop`, and stop every other Albedo
   process that uses this home.
2. Activate your home-manager configuration.
3. If the daemon is not running afterwards, start it with `albedo daemon`.

If `${home.homeDirectory}/.albedo/.settings-recovery` exists, activation refuses
before it changes anything. Start Albedo so it finishes recovery, stop it, then
activate again. Activation merges one file at a time in alphabetical order. If a
later file fails, for example because it holds malformed JSON, the earlier files
stay merged and activation stops. Fix the file and activate again.

When declarations change, home-manager normally restarts a running service.
Reapplying unchanged declarations over interactive edits does not request a
restart, so a running daemon can keep cached settings.
Restart it with `albedo daemon --stop` and `albedo daemon`. With
`systemd.user.startServices = "suggest"` or `false`, run the suggested commands
yourself. See [Daemon service](daemon-lifecycle.md#daemon-service) for lifecycle
limits.

## Tools available to the daemon

The service PATH includes `home.profileDirectory` and `nix.package` when set.
Install the tools the agent needs through `home.packages`. The daemon package
provides its own runtime. The service does not inherit your interactive shell's
PATH, so migrating from `albedo daemon install` can change which tools it finds.

For additional tools, extend the native service environment. On Linux, set
`systemd.user.sessionVariables.PATH` and include the profile and system paths you
need. On macOS, override
`launchd.agents.albedo-daemon.config.EnvironmentVariables.PATH` with `lib.mkForce`.
Include your system or Homebrew directories there if needed. These replace the
service PATH; keep the home-manager profile so the daemon can find its tools.

## Migrate an installed service

Before enabling the declaration, run `albedo daemon uninstall` with the client
that owns your existing service. Then activate your home-manager configuration.
CLI-installed and home-manager services have different names. Leaving both
registered makes service control ambiguous, so Albedo refuses service mutations.
If both are already registered, disable the home-manager service and activate,
uninstall the CLI service, then enable and activate the home-manager service.

Once home-manager owns the declaration, use home-manager to update or remove it.
Albedo refuses `daemon install` and `daemon uninstall` for external declarations.
It can start a supported, already loaded idle service and stop its authenticated
daemon. It never reloads or bootstraps an external declaration. It reads the
loaded registration, not the service file, which must still exist.

## Apply service changes

home-manager owns registration and activation. Linux uses its normal
`systemd.user.startServices` behavior, which defaults to `sd-switch`.
Changed active services normally restart, wanted inactive services can start,
and removed active services stop. With `suggest`, run the suggested commands
yourself. home-manager can skip reload if the user manager is unavailable.
Until the reload, systemd reports `NeedDaemonReload=yes` for a changed unit
and Albedo refuses to start it.

On macOS, home-manager uses the GUI domain and waits for the Nix store before
exec. Its activation handles agent replacement. A disabled launchd override
blocks start until its owner or operator resolves the override. Albedo does not
change it, and home-manager activation does not guarantee that it is cleared.

On macOS, file edits do not change the loaded registration until you activate
again. A failed activation can leave the old loaded definition, and Albedo
starts what the manager holds. Inspect `albedo daemon status` after a change.
Package selection alone does not prove
which daemon is running. See [Daemon service](daemon-lifecycle.md#daemon-service)
for shutdown and kernel survival limits.
