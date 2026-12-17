package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/spf13/cobra"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"
)

func managedWeb(cmd *cobra.Command, deps Dependencies, service loginservice.WebUnit, options webui.Options, save, stop, rotate, noOpen bool) error {
	installed := service.Registered()
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.Stop(ctx); err != nil {
			return err
		}
		_, _ = fmt.Fprintln(out, "Stopped Albedo web. Its login service can start it again. To remove the service and clear saved networks, run albedo web --save without --allow.")
		return nil
	}
	if err := prepareManagedWebOptions(cmd, service, &options, save, installed); err != nil {
		return err
	}
	restart, err := managedWebNeedsRestart(ctx, service, save, rotate)
	if err != nil {
		return err
	}
	upgrade := checkManagedWebUpgrade(cmd, service, installed, restart)
	if upgrade {
		restart = true
	}
	conn, err := deps.Application.Connect(ctx)
	if err != nil {
		return err
	}
	if save {
		forgotten, err := saveManagedWebAllow(ctx, conn, service, options.Allow, installed)
		if err != nil {
			return err
		}
		if forgotten {
			_, _ = fmt.Fprintln(out, "Cleared the saved web networks.")
			return nil
		}
	}
	if err := applyManagedWebService(ctx, service, webGatewayArgs(options), save, installed, restart, rotate, upgrade); err != nil {
		return err
	}
	return waitWebLinks(cmd, deps, noOpen)
}

func prepareManagedWebOptions(cmd *cobra.Command, service loginservice.WebUnit, options *webui.Options, save, installed bool) error {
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
		selection.apply(options)
		limitInheritedNoAuth(saved, options, selection)
		if err := validateWebListener(*options); err != nil {
			return err
		}
	}
	for _, text := range options.Allow {
		if _, err := webui.ParseNetwork(text); err != nil {
			return err
		}
	}
	return nil
}

// managedWebNeedsRestart reports whether the managed service should restart.
// A keyless gateway does not hold the key, so a new link alone needs no
// restart. The stored key is revoked either way.
func managedWebNeedsRestart(ctx context.Context, service loginservice.WebUnit, save, rotate bool) (bool, error) {
	if !rotate || save {
		return save || rotate, nil
	}
	saved, err := installedWebOptions(service)
	if err != nil {
		return false, err
	}
	if manifest, err := webui.ReadManifest(webui.ManifestPath()); err == nil && webui.ManifestAliveContext(ctx, manifest) {
		if err := provenKeyless(manifest); err != nil {
			return false, err
		}
		return !manifest.NoAuth, nil
	}
	return !explicitlyKeyless(saved), nil
}

// checkManagedWebUpgrade reports whether a gateway from another build should be
// restarted because the service starts this installation.
// The restart is checked first and verified after (restartStaleService).
func checkManagedWebUpgrade(cmd *cobra.Command, service loginservice.WebUnit, installed, restart bool) bool {
	if !installed || restart || !service.StartsThisInstallation() {
		return false
	}
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil || !webui.ManifestAliveContext(cmd.Context(), manifest) {
		return false
	}
	switch {
	case staleGateway(manifest, "") && manifest.Mode != webui.LaunchDetached && manifest.Mode != webui.LaunchForeground:
		if err = prepareServiceRestart(cmd.Context(), service, manifest); err != nil {
			_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
			return false
		}
		return true
	case stuckGateway(manifest, ""):
		_, _ = fmt.Fprintf(cmd.ErrOrStderr(), "albedo web is running an older build; run %s\n", serviceByHand(service))
	}
	return false
}

func saveManagedWebAllow(ctx context.Context, conn *daemon.Connection, service loginservice.WebUnit, allow []string, installed bool) (bool, error) {
	settings, settingsErr := daemon.GetSettings(ctx, conn)
	if settingsErr != nil {
		return false, settingsErr
	}
	if err := daemon.SaveWebAllow(ctx, conn, settings.UI.ETag, allow); err != nil {
		return false, fmt.Errorf("cannot save the allowed networks: %w", err)
	}
	if installed && len(allow) == 0 {
		if err := service.Remove(ctx); err != nil {
			return false, err
		}
	} else if manifest, readErr := webui.ReadManifest(webui.ManifestPath()); !installed && readErr == nil && webui.ManifestAliveContext(ctx, manifest) {
		if exited, stopErr := stopGateway(ctx, manifest); !exited {
			return false, stopErr
		}
	}
	return len(allow) == 0, nil
}

func applyManagedWebService(ctx context.Context, service loginservice.WebUnit, args []string, save, installed, restart, rotate, upgrade bool) error {
	// Keep the registration present across reconfiguration. A failed restart
	// can be retried through the same native service.
	if save && installed {
		if err := service.Refresh(ctx, args...); err != nil {
			return err
		}
	}
	if installed && restart {
		if err := service.Stop(ctx); err != nil {
			return err
		}
	}
	if rotate {
		if err := removeStoredWebKey(); err != nil {
			return err
		}
	}
	if save && !installed {
		if err := service.Install(ctx, args...); err != nil {
			return err
		}
	} else if err := service.Start(ctx); err != nil {
		return err
	}
	if upgrade {
		replacement, err := waitWebManifest(ctx)
		if err != nil {
			return err
		}
		return checkUpgraded(replacement, "", serviceByHand(service))
	}
	return nil
}

// Declared registrations remain loaded. Stop the verified gateway cleanly so
// on-failure supervision leaves it stopped, including during key rotation.
func declaredWeb(cmd *cobra.Command, deps Dependencies, unit loginservice.WebUnit, stop, rotate, noOpen bool) error {
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	alive := err == nil && webui.ManifestAliveContext(cmd.Context(), manifest)
	if alive && !stop && (!rotate || manifest.NoAuth) {
		return reuseRunningDeclaredWeb(cmd, deps, manifest, rotate, noOpen)
	}
	pid, err := unit.DeclaredPID(cmd.Context())
	if err != nil {
		return err
	}
	if stop || rotate {
		if err = stopDeclaredWeb(cmd.Context(), unit, manifest, alive, pid); err != nil {
			return err
		}
		if stop {
			return nil
		}
		if err = removeStoredWebKey(); err != nil {
			return err
		}
	}
	if err = unit.StartDeclared(cmd.Context()); err != nil {
		return err
	}
	return waitWebLinks(cmd, deps, noOpen)
}

func reuseRunningDeclaredWeb(cmd *cobra.Command, deps Dependencies, manifest webui.Manifest, rotate, noOpen bool) error {
	// A keyless gateway does not hold the key; revoke it without a restart.
	if rotate {
		if err := provenKeyless(manifest); err != nil {
			return err
		}
		if err := removeStoredWebKey(); err != nil {
			return err
		}
	}
	return waitWebLinks(cmd, deps, noOpen)
}

func stopDeclaredWeb(ctx context.Context, unit loginservice.WebUnit, manifest webui.Manifest, alive bool, pid int) error {
	if pid == 0 && !alive {
		return nil
	}
	if !alive || pid != manifest.PID {
		return fmt.Errorf("%s has no matching ready gateway", unit.Name())
	}
	if exited, stopErr := stopGateway(ctx, manifest); !exited {
		return stopErr
	}
	return nil
}

func waitWebLinks(cmd *cobra.Command, deps Dependencies, noOpen bool) error {
	out := cmd.OutOrStdout()
	manifest, err := waitWebManifest(cmd.Context())
	if err != nil {
		return err
	}
	if urlOnly, _ := cmd.Flags().GetBool("print-url"); !urlOnly {
		_, _ = fmt.Fprintln(out, "Albedo web is running through its login service.")
		_, _ = fmt.Fprint(out, loginservice.LingerNote(cmd.Context()))
	}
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
		if err == nil && webui.ManifestAliveContext(ctx, manifest) {
			return manifest, nil
		}
		select {
		case <-ctx.Done():
			return manifest, fmt.Errorf("web login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "web.log"), ctx.Err())
		case <-ticker.C:
		}
	}
}
