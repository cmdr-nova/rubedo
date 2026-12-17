package cli

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strconv"
	"time"

	"albedo/cli/internal/platform/loginservice"

	"github.com/spf13/cobra"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/webui"
	"albedo/cli/internal/webui/proxyserver"
)

func managedProxy(cmd *cobra.Command, deps Dependencies, service loginService, options webui.Options, quiet, rotate, stop, save, installed bool) error {
	ctx, out := cmd.Context(), cmd.OutOrStdout()
	if stop {
		if err := service.Stop(ctx); err != nil {
			return err
		}
		_, _ = fmt.Fprintln(out, "Stopped Albedo proxy. Its login service can start it again. To remove the service and clear saved networks, run albedo proxy --save without --allow.")
		return nil
	}
	if err := validateManagedProxyFlags(cmd, options, save, installed); err != nil {
		return err
	}
	manifest, readErr := readProxyManifest()
	alive := readErr == nil && webui.ManifestAliveContext(ctx, manifest.Manifest)
	prepared, err := deps.Application.PrepareProxy(ctx)
	if err != nil {
		return err
	}
	forgetting := save && len(options.Allow) == 0
	if !prepared.Enabled && !forgetting {
		_, _ = fmt.Fprintln(out, "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return nil
	}
	if save {
		if err = saveProxyServiceConfig(ctx, prepared.Connection, service, options.Allow, manifest, alive, installed); err != nil {
			return err
		}
		if forgetting {
			_, _ = fmt.Fprintln(out, "Cleared the saved proxy networks.")
			return nil
		}
	}
	key, err := proxyserver.LoadKey(rotate)
	if err != nil {
		return err
	}
	if err = startManagedProxyService(ctx, service, options.Port, quiet, save); err != nil {
		return err
	}
	manifest, err = waitForProxyManifest(ctx)
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintln(out, "Albedo proxy is running through its login service.")
	_, _ = fmt.Fprint(out, loginservice.LingerNote(ctx))
	_, _ = fmt.Fprint(out, "To stop it, run albedo proxy --stop.\n\n")
	manifest.Providers, manifest.Unavailable = prepared.Providers, prepared.Unavailable
	printProxySummary(out, key, manifest)
	return nil
}

func validateManagedProxyFlags(cmd *cobra.Command, options webui.Options, save, installed bool) error {
	if installed && !save {
		if cmd.Flags().Changed("allow") || cmd.Flags().Changed("port") || cmd.Flags().Changed("quiet") || cmd.Flags().Changed("public-url") || cmd.Flags().Changed("tailnet-https") {
			return errors.New("albedo proxy has a login service; use --save to change its networks or port, or albedo proxy --save to forget it")
		}
	}
	if save && (options.Public != "" || options.TailnetHTTPS) {
		return errors.New("the proxy login service does not save --public-url or --tailnet-https")
	}
	return nil
}

func saveProxyServiceConfig(ctx context.Context, conn *daemon.Connection, service loginService, allow []string, manifest proxyManifest, alive, installed bool) error {
	settings, settingsErr := daemon.GetSettings(ctx, conn)
	if settingsErr != nil {
		return settingsErr
	}
	if err := daemon.SaveProxyAllow(ctx, conn, settings.UI.ETag, allow); err != nil {
		return fmt.Errorf("cannot save the allowed networks: %w", err)
	}
	if installed {
		return service.Remove(ctx)
	}
	if alive {
		if exited, err := recordedProxy.stop(ctx, manifest.Manifest); !exited {
			return err
		}
	}
	return nil
}

func startManagedProxyService(ctx context.Context, service loginService, port int, quiet, save bool) error {
	if !save {
		return service.Start(ctx)
	}
	args := []string{"--port", strconv.Itoa(port)}
	if quiet {
		args = append(args, "--quiet")
	}
	return service.Install(ctx, args...)
}

func waitForProxyManifest(ctx context.Context) (proxyManifest, error) {
	ctx, cancel := context.WithTimeout(ctx, webGrace)
	defer cancel()
	ticker := time.NewTicker(25 * time.Millisecond)
	defer ticker.Stop()
	for {
		manifest, err := readProxyManifest()
		if err == nil && webui.ManifestAliveContext(ctx, manifest.Manifest) {
			return manifest, nil
		}
		select {
		case <-ctx.Done():
			return proxyManifest{}, fmt.Errorf("proxy login service did not start (check %s): %w", filepath.Join(config.HomeDir(), "proxy.log"), ctx.Err())
		case <-ticker.C:
		}
	}
}
