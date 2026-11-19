package cli

import (
	"errors"
	"fmt"
	"os"
	"strconv"

	"albedo/cli/internal/config"
	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/webui"
	"github.com/spf13/cobra"
)

func webInstall() *cobra.Command {
	var port int
	var allow []string
	cmd := &cobra.Command{Use: "install", Short: "install or refresh the web login service", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		if port < 0 || port > 65535 {
			return errors.New("port must be between 0 and 65535")
		}
		lock, err := serverLock("web-control")
		if err != nil {
			return err
		}
		defer lock.Close()
		unit, err := loginservice.FindWebForControl(cmd.Context(), config.HomeDir())
		if err != nil {
			return err
		}
		if unit.Declared {
			return fmt.Errorf("%s belongs to an external declaration", unit.Name())
		}
		if os.Getenv("APPIMAGE") != "" {
			return errors.New("install the packaged web gateway before registering a login service")
		}
		options := []string{"--no-open", "--port", strconv.Itoa(port)}
		if unit.SavedOptions != nil && !cmd.Flags().Changed("port") {
			options[2] = unit.SavedOptions[2]
		}
		if unit.SavedOptions != nil && !cmd.Flags().Changed("allow") && !cmd.Flags().Changed("local") {
			options = append(options, unit.SavedOptions[3:]...)
		} else if len(allow) == 0 {
			options = append(options, "--local")
		}
		for _, network := range allow {
			if _, err = webui.ParseNetwork(network); err != nil {
				return err
			}
			options = append(options, "--allow", network)
		}
		needsInstall, err := unit.NeedsInstall(cmd.Context())
		if err != nil {
			return err
		}
		if !needsInstall {
			if err = unit.Refresh(cmd.Context(), options...); err != nil {
				return err
			}
			_, err = fmt.Fprintln(cmd.OutOrStdout(), "refreshed", unit.Name())
			return err
		}
		manifest, err := webui.ReadManifest(webui.ManifestPath())
		if !unit.Registered() && err == nil && webui.ManifestAlive(manifest) {
			return errors.New("stop the running gateway with albedo web --stop before installing its service")
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if err = unit.Install(cmd.Context(), options...); err != nil {
			return err
		}
		if _, err = waitWebManifest(cmd.Context()); err != nil {
			return err
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "installed", unit.Name())
		return err
	}}
	cmd.Flags().Bool("local", false, "serve loopback only")
	cmd.Flags().IntVar(&port, "port", 4317, "port to serve on; 0 picks a free one")
	cmd.Flags().StringArrayVar(&allow, "allow", nil, "allow a network; default is loopback only")
	cmd.MarkFlagsMutuallyExclusive("local", "allow")
	return cmd
}

func webUninstall() *cobra.Command {
	return &cobra.Command{Use: "uninstall", Short: "stop and remove the web login service", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		lock, err := serverLock("web-control")
		if err != nil {
			return err
		}
		defer lock.Close()
		unit, err := loginservice.FindWebForControl(cmd.Context(), config.HomeDir())
		if err != nil {
			return err
		}
		if unit.Declared {
			return fmt.Errorf("%s belongs to an external declaration", unit.Name())
		}
		if unit.Registered() {
			if err = unit.Remove(cmd.Context()); err != nil {
				return err
			}
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "web login service is uninstalled")
		return err
	}}
}

func webStatus() *cobra.Command {
	var jsonOutput bool
	cmd := &cobra.Command{Use: "status", Short: "show web gateway and login service status", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		unit, err := loginservice.FindWeb(config.HomeDir())
		if err != nil {
			return err
		}
		status := struct {
			Service string `json:"service"`
			State   string `json:"state,omitempty"`
			Unit    string `json:"unit"`
			URL     string `json:"url,omitempty"`
			PID     int    `json:"pid,omitempty"`
		}{Service: "not installed", Unit: unit.Name()}
		if unit.Registered() {
			status.Service = "installed"
			status.State, err = unit.State(cmd.Context())
			if err != nil {
				return err
			}
		}
		if unit.Declared {
			status.Service = "externally managed"
		}
		manifest, err := webui.ReadManifest(webui.ManifestPath())
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if err == nil && webui.ManifestAlive(manifest) {
			status.PID = manifest.PID
			status.URL = manifest.URL
		}
		if jsonOutput {
			return writeJSON(cmd.OutOrStdout(), status, false)
		}
		state := "not running"
		if status.PID > 0 {
			state = fmt.Sprintf("running, pid %d, %s", status.PID, status.URL)
		}
		if status.State != "" {
			status.Service += "; " + status.State
		}
		_, err = fmt.Fprintf(cmd.OutOrStdout(), "web: %s\nservice: %s (%s)\n", state, status.Service, status.Unit)
		return err
	}}
	cmd.Flags().BoolVar(&jsonOutput, "json", false, "print structured status")
	return cmd
}
