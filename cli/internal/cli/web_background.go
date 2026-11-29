package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"slices"
	"strconv"
	"time"

	"albedo/cli/internal/config"
	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func backgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, save, stop, rotate, noOpen bool) error {
	home := config.HomeDir()
	lock, lockErr := serverLock("web-control")
	if lockErr != nil {
		return lockErr
	}
	defer lock.Close()
	unit, serviceErr := loginservice.FindWebForControl(cmd.Context(), home)
	if serviceErr != nil {
		return serviceErr
	}
	if unit.Declared {
		if save || webListenerFlagsChanged(cmd) {
			return externalWebServiceError(unit)
		}
		return declaredWeb(cmd, deps, unit, stop, rotate, noOpen)
	}
	if save || unit.Registered() {
		return managedWeb(cmd, deps, unit, options, save, stop, rotate, noOpen)
	}
	var selection webSelection
	if !stop {
		selection, serviceErr = webGatewaySelection(cmd, true)
		if serviceErr != nil {
			return serviceErr
		}
		selection.apply(&options)
	}
	manifest, manifestErr := webui.ReadManifest(webui.ManifestPath())
	alive := manifestErr == nil && webui.ManifestAlive(manifest)
	running := manifest.Options
	if alive && !stop {
		bind := explicitBind(options)
		if cmd.Flags().Changed("port") && (bind == nil || bind.Port() == "") && options.Port != running.Port ||
			cmd.Flags().Changed("local") && options.Local != running.Local ||
			cmd.Flags().Changed("public-url") && options.Public != running.Public ||
			cmd.Flags().Changed("tailnet-https") && options.TailnetHTTPS != running.TailnetHTTPS ||
			cmd.Flags().Changed("allow") && !options.SameAllow(running) ||
			selection.BindURL != nil && options.BindURL != running.BindURL ||
			selection.NoAuth != nil && !sameAuthOverride(options, running) {
			return errDifferentOptions
		}
	}
	// A gateway from another build is replaced with the same options and key,
	// when it is a detached gateway that proves it owns web.json.
	upgrade := false
	dist := ""
	if alive && !stop {
		dist = detachedWebDist(manifest, deps.ProjectRoot)
	}
	if alive && !stop && staleGateway(manifest, dist) {
		if err := detachedReplaceable(manifest); err != nil {
			fmt.Fprintln(cmd.ErrOrStderr(), err)
		} else {
			upgrade = true
		}
	} else if alive && !stop && stuckGateway(manifest, dist) {
		fmt.Fprintln(cmd.ErrOrStderr(), errReplaceByHand)
	}
	// A failed replacement left the gateway it stopped to be started again.
	restore := !alive && manifestErr == nil && manifest.Restore
	if stop && restore {
		if err := os.Remove(webui.ManifestPath()); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if (rotate || upgrade || restore) && manifestErr == nil && !stop {
		// Restart how the last server was published, even if it died without
		// removing web.json: its tailscale handler still points at the port.
		// What this command selected explicitly still wins.
		options = relaunchOptions(cmd, manifest, options, selection)
	}
	// A keyless gateway does not hold the key, so a new link needs no restart.
	restartLive := alive && !stop && (upgrade || rotate && !manifest.NoAuth)
	var launch gatewayLaunch
	if !stop && (!alive || restartLive) {
		// Everything the new gateway needs is checked while the old one
		// still serves.
		var recorded *webui.Manifest
		if manifestErr == nil && (rotate || upgrade || restore) {
			recorded = &manifest
		}
		var err error
		if launch, err = prepareGateway(recorded, options, deps.ProjectRoot); err != nil {
			if upgrade {
				return fmt.Errorf("albedo web is still running the older build: %w", err)
			}
			return err
		}
	}
	stopped := false
	if alive && (stop || restartLive) {
		// A gateway killed after the grace period has exited too, so its
		// replacement starts. One that may still serve keeps web.json.
		result, err := stopGateway(manifest)
		if !result.exited() {
			return err
		}
		if err != nil {
			fmt.Fprintln(cmd.ErrOrStderr(), err)
		}
		alive = false
		stopped = true
	}
	// A tailnet gateway that died without cleaning up left its handler
	// pointing at the recorded port, which the replacement may take.
	if (rotate || upgrade || restore) && manifestErr == nil && !stop && !alive && staleTailnet(manifest.Options, options) {
		releaseTailnet(cmd, manifest.Port)
	}
	if stop {
		// A server that died without cleaning up left its handler behind.
		if manifest.TailnetHTTPS {
			releaseTailnet(cmd, manifest.Port)
		}
		message := "Albedo web is not running."
		if stopped {
			message = "Albedo web stopped."
		}
		_, err := fmt.Fprintln(cmd.OutOrStdout(), message)
		return err
	}
	if rotate {
		// Revoke the stored key even when no running gateway uses it, so an old
		// link stays dead once sign-in returns.
		if err := os.Remove(webui.KeyPath()); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	if !alive {
		if restartLive {
			// This command stopped a working gateway: a failed start keeps its
			// settings for the next albedo web.
			var err error
			if manifest, err = startReplacement(cmd.Context(), manifest, launch); err != nil {
				return err
			}
		} else {
			if err := startWebGateway(cmd.Context(), launch); err != nil {
				return err
			}
			if manifest, manifestErr = webui.ReadManifest(webui.ManifestPath()); manifestErr != nil {
				return manifestErr
			}
		}
	}
	return printRunningWebLinks(cmd, deps, manifest, noOpen)
}

// relaunchOptions starts from the options a recorded gateway ran with and
// applies the flags this command changed, then the bind URL and sign-in
// selection from flags, environment, or web.toml. A changed option clears a
// recorded one it cannot be combined with.
//
// The recorded no-sign-in choice is dropped when it would reach past loopback
// for the first time (limitInheritedNoAuth, limitRecordedNoAuth).
func relaunchOptions(cmd *cobra.Command, manifest webui.Manifest, requested webui.Options, selection webSelection) webui.Options {
	recorded := manifest.Options
	options := recorded
	flags := cmd.Flags()
	if flags.Changed("port") {
		options.Port = requested.Port
	}
	if flags.Changed("allow") {
		options.Allow, options.Local = requested.Allow, false
	}
	if flags.Changed("local") {
		options.Local = requested.Local
		if options.Local {
			options.Allow, options.TailnetHTTPS = nil, false
		}
	}
	if flags.Changed("public-url") {
		options.Public, options.TailnetHTTPS = requested.Public, false
	}
	if flags.Changed("tailnet-https") && requested.TailnetHTTPS != options.TailnetHTTPS {
		options.TailnetHTTPS, options.Public = requested.TailnetHTTPS, ""
		if options.TailnetHTTPS {
			options.Local = false
		}
	}
	// A recorded public origin of a tailnet-https gateway is its claim, which
	// goes with the tailnet handler.
	if recorded.TailnetHTTPS && !options.TailnetHTTPS && !flags.Changed("public-url") {
		options.Public = ""
	}
	selection.apply(&options)
	limitInheritedNoAuth(recorded, &options, selection)
	limitRecordedNoAuth(manifest, &options, selection)
	return options
}

// staleTailnet reports whether a relaunch stops using the tailscale serve
// handler the recorded gateway claimed.
func staleTailnet(recorded, relaunch webui.Options) bool {
	return recorded.TailnetHTTPS && (!relaunch.TailnetHTTPS || relaunch.Port != recorded.Port)
}

// errDifferentOptions is a running gateway whose options this command would
// change. Only a stop changes them.
var errDifferentOptions = errors.New("albedo web is already serving with different options; run albedo web --stop first")

// errUnprovenListener is a recorded listener that did not prove it is the
// gateway, so it gets no sign-in link: the key would sign a stranger in.
var errUnprovenListener = errors.New("albedo web cannot prove that the listener in web.json is its gateway, so it printed no sign-in link; stop the gateway from its terminal or service manager, then run albedo web")

// printRunningWebLinks prints the links of the gateway recorded in manifest.
// A keyed link goes only to a listener that proves it is that gateway, which
// a gateway in a terminal or under a service manager can do even though this
// command may not replace it.
func printRunningWebLinks(cmd *cobra.Command, deps Dependencies, manifest webui.Manifest, noOpen bool) error {
	if manifest.NoAuth {
		return printWebLinks(cmd, deps, "", manifest, noOpen)
	}
	if !webui.ProveGateway(manifest) {
		return errUnprovenListener
	}
	key, err := os.ReadFile(webui.KeyPath())
	if err != nil {
		return err
	}
	return printWebLinks(cmd, deps, string(key), manifest, noOpen)
}

// serveArgs is the command line that starts this server in the background, so
// the child reaches the same networks and prints the same origin. A recorded
// origin that no longer parses is left out, rather than handed to the child to
// reject.
func serveArgs(options webui.Options) []string {
	args := []string{"--serve", "--no-open", "--port", strconv.Itoa(options.Port)}
	args = append(args, webGatewayArgs(options)...)
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	if options.Local {
		args = append(args, "--local")
	}
	switch public := options.PublicOrigin(); {
	case options.TailnetHTTPS:
		args = append(args, "--tailnet-https")
	case public != nil:
		args = append(args, "--public-url", public.String())
	}
	return args
}

// webGrace is how long a background server may take to start or stop: a claim
// on tailscale serve runs up to five tailscale commands.
const webGrace = 30 * time.Second

// releaseTailnet removes the tailscale serve handler for the listener on port,
// even after Ctrl-C, and says so when it cannot.
func releaseTailnet(cmd *cobra.Command, port int) {
	if err := webui.NewServe(port).Release(context.WithoutCancel(cmd.Context())); err != nil {
		fmt.Fprintf(cmd.ErrOrStderr(), "could not remove the tailscale serve handler: %v\n", err)
	}
}

// printWebLinks prints the link that signs this machine in, the links other
// devices reach the server by, and a QR code of the first of those.
func printWebLinks(cmd *cobra.Command, deps Dependencies, key string, manifest webui.Manifest, noOpen bool) error {
	out := cmd.OutOrStdout()
	direct := func(host string) string {
		return webui.LaunchLink(&url.URL{Scheme: "http", Host: net.JoinHostPort(host, strconv.Itoa(manifest.Port))}, key)
	}
	listener, err := url.Parse(manifest.URL)
	if err != nil {
		return err
	}
	link := webui.LaunchLink(listener, key)
	var reachable []string
	public := manifest.PublicOrigin()
	if public != nil {
		link = webui.LaunchLink(public, key)
		reachable = append(reachable, link)
	}
	if _, err := fmt.Fprintf(out, "Albedo web is serving at %s\n", link); err != nil {
		return err
	}
	// A public origin on the tailnet's own name is this machine over https; its
	// direct http links would only lose the secure origin (notifications,
	// clipboard).
	tailnetPublic := public != nil && slices.Contains(manifest.Names, public.Hostname())
	if len(manifest.Names) > 0 && !tailnetPublic {
		onTailnet := direct(manifest.Names[0])
		fmt.Fprintf(out, "  on your tailnet: %s\n", onTailnet)
		reachable = append(reachable, onTailnet)
	}
	for _, address := range manifest.Addresses {
		if tailnetPublic && webui.TailscaleNetwork.Contains(net.ParseIP(address)) {
			continue
		}
		shared := direct(address)
		fmt.Fprintf(out, "  on the network: %s\n", shared)
		reachable = append(reachable, shared)
	}
	// Only a link another device can reach is worth scanning.
	if len(reachable) > 0 {
		if code := terminalQR(out, reachable[0]); code != "" {
			fmt.Fprintf(out, "\n%s", code)
		}
	}
	if !noOpen && deps.Terminal != nil && deps.Terminal.OpenBrowser != nil {
		deps.Terminal.OpenBrowser(link)
	}
	return nil
}
