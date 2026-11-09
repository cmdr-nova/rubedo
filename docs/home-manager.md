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
