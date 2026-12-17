package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"albedo/cli/internal/app"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/webui"
	"albedo/cli/internal/webui/proxyserver"
)

type proxyManifest struct {
	webui.Manifest

	Started     time.Time           `json:"started"`
	Quiet       bool                `json:"quiet,omitempty"`
	Providers   []app.ProxyProvider `json:"providers"`
	Unavailable []string            `json:"unavailable,omitempty"`
}

// errUnprovenProxy is a recorded proxy that did not prove it wrote
// proxy.json, so this command signals nothing.
var errUnprovenProxy = errors.New("albedo proxy cannot prove that the process in proxy.json is its server, so it was not stopped; stop it from its terminal or service manager")

// recordedProxy is the proxy recorded in proxy.json. It proves itself the way
// the web gateway does, and runs from the albedo executable.
var recordedProxy = recordedServer{name: "albedo proxy", owned: func(m webui.Manifest) bool {
	return webui.ProveGateway(m) && processRunsImage(m.PID, func(target string) bool {
		return strings.Contains(filepath.Base(target), "albedo")
	})
}, refuse: func(webui.Manifest) error { return errUnprovenProxy }}

func proxyManifestPath() string { return filepath.Join(config.HomeDir(), "proxy.json") }

func readProxyManifest() (proxyManifest, error) {
	data, err := os.ReadFile(proxyManifestPath())
	if err != nil {
		return proxyManifest{}, err
	}
	var manifest proxyManifest
	err = json.Unmarshal(data, &manifest)
	return manifest, err
}

func writeProxyManifest(manifest proxyManifest) error {
	data, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(config.HomeDir(), ".proxy.json-*")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(file.Name()) }()
	_, err = file.Write(data)
	if err = errors.Join(err, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), proxyManifestPath())
}

func backgroundProxy(cmd *cobra.Command, deps Dependencies, options webui.Options, quiet, rotate, stop, save bool) error {
	if err := os.MkdirAll(config.HomeDir(), 0o700); err != nil {
		return err
	}
	if handled, err := maybeManagedProxy(cmd, deps, options, quiet, rotate, stop, save); handled {
		return err
	}
	manifest, readErr := readProxyManifest()
	alive := readErr == nil && webui.ManifestAliveContext(cmd.Context(), manifest.Manifest)
	out := cmd.OutOrStdout()
	if stop {
		return stopBackgroundProxy(cmd, manifest, alive)
	}
	if alive && proxyFlagsDiffer(cmd, options, quiet, manifest) {
		return errors.New("albedo proxy is already serving with different options; run albedo proxy --stop first")
	}
	prepared, err := deps.Application.PrepareProxy(cmd.Context())
	if err != nil {
		return err
	}
	if !prepared.Enabled {
		_, err = fmt.Fprintln(out, "The proxy extension is off. Open /extensions in the terminal client and enable the proxy extension, then run albedo proxy again.")
		return err
	}
	key, err := proxyserver.LoadKey(rotate)
	if err != nil {
		return err
	}
	if !alive {
		manifest, err = startBackgroundProxy(cmd, options, quiet)
		if err != nil {
			return err
		}
		_, _ = fmt.Fprintf(out, "Albedo proxy is running in the background on %s/v1.\n", manifest.URL)
	} else {
		_, _ = fmt.Fprintf(out, "Albedo proxy has been running since %s on %s/v1.\n", proxyStarted(manifest.Started), manifest.URL)
	}
	_, _ = fmt.Fprint(out, "To stop it, run albedo proxy --stop.\n\n")
	manifest.Providers, manifest.Unavailable = prepared.Providers, prepared.Unavailable
	printProxySummary(out, key, manifest)
	return nil
}

func maybeManagedProxy(cmd *cobra.Command, deps Dependencies, options webui.Options, quiet, rotate, stop, save bool) (bool, error) {
	service, serviceErr := userLoginService("proxy")
	if serviceErr != nil {
		if save {
			return true, serviceErr
		}
		return false, nil
	}
	installed, err := service.Installed()
	if err != nil {
		return true, err
	}
	if !save && !installed {
		return false, nil
	}
	return true, managedProxy(cmd, deps, service, options, quiet, rotate, stop, save, installed)
}

func stopBackgroundProxy(cmd *cobra.Command, manifest proxyManifest, alive bool) error {
	out := cmd.OutOrStdout()
	if !alive {
		if manifest.TailnetHTTPS {
			releaseTailnet(cmd, manifest.Port)
		}
		_, err := fmt.Fprintln(out, "Albedo proxy is not running.")
		return err
	}
	if exited, err := recordedProxy.stop(cmd.Context(), manifest.Manifest); !exited {
		return err
	} else if err != nil {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
	}
	_, err := fmt.Fprintf(out, "Stopped Albedo proxy on %s/v1.\n", manifest.URL)
	return err
}

func proxyFlagsDiffer(cmd *cobra.Command, options webui.Options, quiet bool, manifest proxyManifest) bool {
	return cmd.Flags().Changed("port") && options.Port != manifest.Port ||
		cmd.Flags().Changed("allow") && !options.SameAllow(manifest.Options) ||
		cmd.Flags().Changed("public-url") && options.Public != manifest.Public ||
		cmd.Flags().Changed("tailnet-https") && options.TailnetHTTPS != manifest.TailnetHTTPS ||
		cmd.Flags().Changed("quiet") && quiet != manifest.Quiet
}

func startBackgroundProxy(cmd *cobra.Command, options webui.Options, quiet bool) (proxyManifest, error) {
	args := []string{"proxy", "--serve", "--port", strconv.Itoa(options.Port)}
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	if quiet {
		args = append(args, "--quiet")
	}
	if options.TailnetHTTPS {
		args = append(args, "--tailnet-https")
	} else if options.Public != "" {
		args = append(args, "--public-url", options.Public)
	}
	var manifest proxyManifest
	err := startDetached(cmd.Context(), args, filepath.Join(config.HomeDir(), "proxy.log"), func(pid int) bool {
		manifest, _ = readProxyManifest()
		return manifest.PID == pid && webui.ManifestAlive(manifest.Manifest)
	})
	return manifest, err
}

func proxyStarted(started time.Time) string {
	local, now := started.Local(), time.Now()
	layout := "3:04 pm"
	if local.Year() != now.Year() {
		layout = "2 Jan 2006 at 3:04 pm"
	} else if local.YearDay() != now.YearDay() {
		layout = "2 Jan at 3:04 pm"
	}
	return strings.ToLower(local.Format(layout))
}

func printProxySummary(out io.Writer, key string, manifest proxyManifest) {
	_, _ = fmt.Fprintf(out, "Base URL: %s/v1\n", manifest.URL)
	for _, address := range append(manifest.Names, manifest.Addresses...) {
		_, _ = fmt.Fprintf(out, "          http://%s/v1\n", net.JoinHostPort(address, strconv.Itoa(manifest.Port)))
	}
	if manifest.Public != "" {
		_, _ = fmt.Fprintf(out, "          %s/v1\n", manifest.Public)
	}
	_, _ = fmt.Fprintf(out, "API key:  %s\n\nProviders:\n", key)
	for _, provider := range manifest.Providers {
		name := provider.Name
		if name == "openai" {
			name = "openai-compatible"
		}
		unit := "models"
		if len(provider.Models) == 1 {
			unit = "model"
		}
		_, _ = fmt.Fprintf(out, "  %s: %d %s\n", name, len(provider.Models), unit)
		if len(provider.Models) > 0 {
			label := ""
			if len(provider.Models) > 3 {
				label = "Examples: "
			}
			_, _ = fmt.Fprintf(out, "    %s%s\n", label, strings.Join(provider.Models[:min(3, len(provider.Models))], ", "))
		}
	}
	if len(manifest.Providers) == 0 {
		_, _ = fmt.Fprintln(out, "  none configured; run albedo login to add one")
	}
	for _, profile := range manifest.Unavailable {
		_, _ = fmt.Fprintf(out, "  %s: unavailable (check its provider settings)\n", profile)
	}
}
