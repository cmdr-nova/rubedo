package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/webui"
	"github.com/spf13/cobra"
)

func managedWeb(cmd *cobra.Command, deps Dependencies, service loginservice.WebUnit, options webui.Options, save, stop, rotate, noOpen bool) error {
	installed := service.Registered()
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.Stop(ctx); err != nil {
			return err
		}
		fmt.Fprintln(out, "Stopped Albedo web. Its login service can start it again. To remove the service and clear saved networks, run albedo web --save without --allow.")
		return nil
	}
	if installed && !save && webListenerFlagsChanged(cmd) {
		return errors.New("albedo web has a login service; use albedo web install to change its listener, or albedo web uninstall to remove it")
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the web login service does not save --public-url or --tailnet-https")
	}
	if save && len(options.Allow) > 0 {
		var saved webui.Options
		if installed {
			var err error
			if saved, err = installedWebOptions(service); err != nil {
				return err
			}
			options.BindURL, options.NoAuthOverride = saved.BindURL, saved.NoAuthOverride
		}
		selection, err := webGatewaySelection(cmd, true)
		if err != nil {
			return err
		}
		selection.apply(&options)
		limitInheritedNoAuth(saved, &options, selection)
		if err := validateWebListener(options); err != nil {
			return err
		}
	}
	// A keyless gateway does not hold the key, so a new link alone needs no
	// restart. The stored key is revoked either way.
	restart := save || rotate
	if rotate && !save {
		saved, err := installedWebOptions(service)
		if err != nil {
			return err
		}
		if manifest, err := webui.ReadManifest(webui.ManifestPath()); err == nil && webui.ManifestAlive(manifest) {
			if err := provenKeyless(manifest); err != nil {
				return err
			}
			restart = !manifest.NoAuth
		} else {
			restart = !explicitlyKeyless(saved)
		}
	}
	// A gateway from another build restarts when the service starts this
	// installation. A service that starts another one would start the same
	// build again.
	// The restart is checked first and verified after (restartStaleService).
	upgrade := false
	if installed && !restart && service.StartsThisInstallation() {
		if manifest, err := webui.ReadManifest(webui.ManifestPath()); err == nil && webui.ManifestAlive(manifest) {
			switch {
			case staleGateway(manifest, "") && manifest.Mode != webui.LaunchDetached && manifest.Mode != webui.LaunchForeground:
				if err = prepareServiceRestart(ctx, service, manifest); err != nil {
					fmt.Fprintln(cmd.ErrOrStderr(), err)
				} else {
					restart, upgrade = true, true
				}
			case stuckGateway(manifest, ""):
				fmt.Fprintf(cmd.ErrOrStderr(), "albedo web is running an older build; run %s\n", serviceByHand(service))
			}
		}
	}
	for _, text := range options.Allow {
		if _, err := webui.ParseNetwork(text); err != nil {
			return err
		}
	}
	conn, err := deps.Application.Connect(ctx)
	if err != nil {
		return err
	}
	if save {
		settings, settingsErr := daemon.GetSettings(ctx, conn)
		if settingsErr != nil {
			return settingsErr
		}
		if err = daemon.SaveWebAllow(ctx, conn, settings.UI.ETag, options.Allow); err != nil {
			return fmt.Errorf("cannot save the allowed networks: %w", err)
		}
		if installed && len(options.Allow) == 0 {
			if err = service.Remove(ctx); err != nil {
				return err
			}
		} else if manifest, readErr := webui.ReadManifest(webui.ManifestPath()); !installed && readErr == nil && webui.ManifestAlive(manifest) {
			if result, stopErr := stopGateway(manifest); !result.exited() {
				return stopErr
			}
		}
		if len(options.Allow) == 0 {
			fmt.Fprintln(out, "Cleared the saved web networks.")
			return nil
		}
	}
	// Keep the registration present across reconfiguration. A failed restart
	// can be retried through the same native service.
	args := append([]string{"--no-open", "--port", strconv.Itoa(options.Port)}, webGatewayArgs(options)...)
	if save && installed {
		if err = service.Refresh(ctx, args...); err != nil {
			return err
		}
	}
	if installed && restart {
		if err = service.Stop(ctx); err != nil {
			return err
		}
	}
	if rotate {
		if err = os.Remove(webui.KeyPath()); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if save && !installed {
		if err = service.Install(ctx, args...); err != nil {
			return err
		}
	} else if err = service.Start(ctx); err != nil {
		return err
	}
	if upgrade {
		replacement, err := waitWebManifest(ctx)
		if err != nil {
			return err
		}
		if err = checkUpgraded(replacement, "", serviceByHand(service)); err != nil {
			return err
		}
	}
	return waitWebLinks(cmd, deps, noOpen)
}

// Declared registrations remain loaded. Stop the verified gateway cleanly so
// on-failure supervision leaves it stopped, including during key rotation.
func declaredWeb(cmd *cobra.Command, deps Dependencies, unit loginservice.WebUnit, stop, rotate, noOpen bool) error {
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	alive := err == nil && webui.ManifestAlive(manifest)
	if alive && !stop && (!rotate || manifest.NoAuth) {
		// A keyless gateway does not hold the key; revoke it without a restart.
		if rotate {
			if err = provenKeyless(manifest); err != nil {
				return err
			}
			if err = os.Remove(webui.KeyPath()); err != nil && !os.IsNotExist(err) {
				return err
			}
		}
		return waitWebLinks(cmd, deps, noOpen)
	}
	pid, err := unit.DeclaredPID(cmd.Context())
	if err != nil {
		return err
	}
	if stop || rotate {
		if pid != 0 || alive {
			if !alive || pid != manifest.PID {
				return fmt.Errorf("%s has no matching ready gateway", unit.Name())
			}
			if result, stopErr := stopGateway(manifest); !result.exited() {
				return stopErr
			}
		}
		if stop {
			return nil
		}
		if err = os.Remove(webui.KeyPath()); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if err = unit.StartDeclared(cmd.Context()); err != nil {
		return err
	}
	return waitWebLinks(cmd, deps, noOpen)
}
func waitWebLinks(cmd *cobra.Command, deps Dependencies, noOpen bool) error {
	out := cmd.OutOrStdout()
	manifest, err := waitWebManifest(cmd.Context())
	if err != nil {
		return err
	}
	fmt.Fprintln(out, "Albedo web is running through its login service.")
	fmt.Fprint(out, loginservice.LingerNote(cmd.Context()))
	return printRunningWebLinks(cmd, deps, manifest, noOpen)
}

func waitWebManifest(parent context.Context) (webui.Manifest, error) {
	ctx, cancel := context.WithTimeout(parent, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	var err error
	var manifest webui.Manifest
	for {
		manifest, err = webui.ReadManifest(webui.ManifestPath())
		if err == nil && webui.ManifestAlive(manifest) {
			return manifest, nil
		}
		select {
		case <-ctx.Done():
			return manifest, fmt.Errorf("web login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "web.log"), ctx.Err())
		case <-ticker.C:
		}
	}
}
