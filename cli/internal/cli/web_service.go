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
		fmt.Fprintln(out, "stopped albedo web. it will return at the next login; forget it with: albedo web --save")
		return nil
	}
	if installed && !save && (cmd.Flags().Changed("local") || cmd.Flags().Changed("allow") || cmd.Flags().Changed("port") || cmd.Flags().Changed("public-url") || cmd.Flags().Changed("tailnet-https")) {
		return errors.New("albedo web has a login service; use albedo web install to change its listener, or albedo web uninstall to remove it")
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the web login service does not save --public-url or --tailnet-https")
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
			if err = stopDetached(manifest.PID); err != nil {
				return err
			}
		}
		if len(options.Allow) == 0 {
			fmt.Fprintln(out, "forgot the web networks and removed its login service.")
			return nil
		}
	}
	// Keep the registration present across reconfiguration. A failed restart
	// can be retried through the same native service.
	args := []string{"--no-open", "--port", strconv.Itoa(options.Port)}
	if save && installed {
		if err = service.Refresh(ctx, args...); err != nil {
			return err
		}
	}
	if installed && (save || rotate) {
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
	if alive && !stop && !rotate {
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
			if err = stopDetached(pid); err != nil {
				return err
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
	key, err := os.ReadFile(webui.KeyPath())
	if err != nil {
		return err
	}
	fmt.Fprintln(out, "albedo web is running through its login service.")
	fmt.Fprint(out, loginservice.LingerNote(cmd.Context()))
	return printWebLinks(cmd, deps, string(key), manifest, noOpen)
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
