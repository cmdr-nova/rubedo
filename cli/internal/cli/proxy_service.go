package cli

import (
	"albedo/cli/internal/loginservice"
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strconv"
	"time"

	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"albedo/cli/internal/proxyserver"
	"albedo/cli/internal/webui"
	"github.com/spf13/cobra"
)

func managedProxy(cmd *cobra.Command, deps Dependencies, service loginService, options webui.Options, quiet, rotate, stop, save, installed bool) error {
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.Stop(ctx); err != nil {
			return err
		}
		fmt.Fprintln(out, "Stopped Albedo proxy. Its login service can start it again. To remove the service and clear saved networks, run albedo proxy --save without --allow.")
		return nil
	}
	manifest, readErr := readProxyManifest()
	alive := readErr == nil && webui.ManifestAlive(manifest.Manifest)
	if installed && !save {
		if cmd.Flags().Changed("allow") || cmd.Flags().Changed("port") || cmd.Flags().Changed("quiet") || cmd.Flags().Changed("public-url") || cmd.Flags().Changed("tailnet-https") {
			return errors.New("albedo proxy has a login service; use --save to change its networks or port, or albedo proxy --save to forget it")
		}
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the proxy login service does not save --public-url or --tailnet-https")
	}
	prepared, err := deps.Application.PrepareProxy(ctx)
	if err != nil {
		return err
	}
	forgetting := save && len(options.Allow) == 0
	if !prepared.Enabled && !forgetting {
		fmt.Fprintln(out, "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return nil
	}
	if save {
		settings, settingsErr := daemon.GetSettings(ctx, prepared.Connection)
		if settingsErr != nil {
			return settingsErr
		}
		if err = daemon.SaveProxyAllow(ctx, prepared.Connection, settings.UI.ETag, options.Allow); err != nil {
			return fmt.Errorf("cannot save the allowed networks: %w", err)
		}
		if installed {
			if err := service.Remove(ctx); err != nil {
				return err
			}
		} else if alive {
			if result, err := recordedProxy.stop(manifest.Manifest); !result.exited() {
				return err
			}
		}
		if forgetting {
			fmt.Fprintln(out, "Cleared the saved proxy networks.")
			return nil
		}
	}
	key, err := proxyserver.LoadKey(rotate)
	if err != nil {
		return err
	}
	if save {
		args := []string{"--port", strconv.Itoa(options.Port)}
		if quiet {
			args = append(args, "--quiet")
		}
		if err = service.Install(ctx, args...); err != nil {
			return err
		}
	} else if err = service.Start(ctx); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		manifest, err = readProxyManifest()
		if err == nil && webui.ManifestAlive(manifest.Manifest) {
			break
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("proxy login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "proxy.log"), ctx.Err())
		case <-ticker.C:
		}
	}
	fmt.Fprintln(out, "Albedo proxy is running through its login service.")
	fmt.Fprint(out, loginservice.LingerNote(ctx))
	fmt.Fprint(out, "To stop it, run albedo proxy --stop.\n\n")
	manifest.Providers, manifest.Unavailable = prepared.Providers, prepared.Unavailable
	printProxySummary(out, key, manifest)
	return nil
}
