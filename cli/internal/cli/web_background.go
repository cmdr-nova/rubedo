package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"slices"
	"sync"
	"time"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
)

func backgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, save, stop, rotate, noOpen bool) error {
	home := config.HomeDir()
	lock, lockErr := serverLock("web-control")
	if lockErr != nil {
		return lockErr
	}
	defer func() { _ = lock.Close() }()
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
	return detachedBackgroundWeb(cmd, deps, options, stop, rotate, noOpen)
}

func detachedBackgroundWeb(cmd *cobra.Command, deps Dependencies, options webui.Options, stop, rotate, noOpen bool) error {
	manifest, manifestErr := webui.ReadManifest(webui.ManifestPath())
	alive := manifestErr == nil && webui.ManifestAliveContext(cmd.Context(), manifest)
	if stop {
		return stopDetachedWeb(cmd, manifest, manifestErr, alive)
	}
	plan, err := planDetachedWeb(cmd, deps.ProjectRoot, manifest, manifestErr, alive, options, rotate)
	if err != nil {
		return err
	}
	manifest, err = applyDetachedWeb(cmd, manifest, manifestErr, alive, rotate, plan)
	if err != nil {
		return err
	}
	return printRunningWebLinks(cmd, deps, manifest, noOpen)
}

type detachedWebPlan struct {
	launch      gatewayLaunch
	options     webui.Options
	upgrade     bool
	restore     bool
	restartLive bool
}

func planDetachedWeb(cmd *cobra.Command, projectRoot string, manifest webui.Manifest, manifestErr error, alive bool, options webui.Options, rotate bool) (detachedWebPlan, error) {
	options, selection, err := applyDetachedSelection(cmd, options, alive, manifest)
	if err != nil {
		return detachedWebPlan{}, err
	}
	// A gateway from another build is replaced with the same options and key,
	// when it is a detached gateway that proves it owns web.json.
	upgrade := alive && checkDetachedUpgrade(cmd, manifest, projectRoot)
	// A failed replacement left the gateway it stopped to be started again.
	restore := !alive && manifestErr == nil && manifest.Restore
	if shouldRelaunchManifest(rotate, upgrade, restore, manifestErr) {
		// Restart how the last server was published, even if it died without
		// removing web.json: its tailscale handler still points at the port.
		// What this command selected explicitly still wins.
		options = relaunchOptions(cmd, manifest, options, selection)
	}
	// A keyless gateway does not hold the key, so a new link needs no restart.
	if rotate && alive {
		if err = provenKeyless(manifest); err != nil {
			return detachedWebPlan{}, err
		}
	}
	restartLive := shouldRestartLiveWeb(alive, upgrade, rotate, manifest)
	var launch gatewayLaunch
	if !alive || restartLive {
		launch, err = prepareDetachedLaunch(manifest, manifestErr, options, projectRoot, rotate, upgrade, restore)
		if err != nil {
			return detachedWebPlan{}, err
		}
	}
	return detachedWebPlan{
		options:     options,
		launch:      launch,
		upgrade:     upgrade,
		restore:     restore,
		restartLive: restartLive,
	}, nil
}

func applyDetachedSelection(cmd *cobra.Command, options webui.Options, alive bool, manifest webui.Manifest) (webui.Options, webSelection, error) {
	selection, err := webGatewaySelection(cmd, true)
	if err != nil {
		return webui.Options{}, webSelection{}, err
	}
	selection.apply(&options)
	if alive && webOptionsConflict(cmd, options, manifest.Options, selection) {
		return webui.Options{}, webSelection{}, errDifferentOptions
	}
	return options, selection, nil
}

func shouldRelaunchManifest(rotate, upgrade, restore bool, manifestErr error) bool {
	return manifestErr == nil && (rotate || upgrade || restore)
}

func shouldRestartLiveWeb(alive, upgrade, rotate bool, manifest webui.Manifest) bool {
	return alive && (upgrade || (rotate && !manifest.NoAuth))
}

func applyDetachedWeb(cmd *cobra.Command, manifest webui.Manifest, manifestErr error, alive, rotate bool, plan detachedWebPlan) (webui.Manifest, error) {
	if plan.restartLive {
		if err := stopLiveGateway(cmd, manifest); err != nil {
			return webui.Manifest{}, err
		}
		alive = false
	}
	// A tailnet gateway that died without cleaning up left its handler
	// pointing at the recorded port, which the replacement may take.
	if (rotate || plan.upgrade || plan.restore) && manifestErr == nil && !alive && staleTailnet(manifest.Options, plan.options) {
		releaseTailnet(cmd, manifest.Port)
	}
	if rotate {
		if err := removeStoredWebKey(); err != nil {
			return webui.Manifest{}, err
		}
	}
	if !alive {
		return launchDetachedWeb(cmd.Context(), manifest, plan.launch, plan.restartLive)
	}
	return manifest, nil
}

func stopDetachedWeb(cmd *cobra.Command, manifest webui.Manifest, manifestErr error, alive bool) error {
	if !alive && manifestErr == nil && manifest.Restore {
		if err := os.Remove(webui.ManifestPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	stopped := false
	if alive {
		if err := stopLiveGateway(cmd, manifest); err != nil {
			return err
		}
		stopped = true
	}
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

func webOptionsConflict(cmd *cobra.Command, options, running webui.Options, selection webSelection) bool {
	return webFlagOptionsConflict(cmd, options, running) || webSelectionConflict(options, running, selection)
}

func webFlagOptionsConflict(cmd *cobra.Command, options, running webui.Options) bool {
	flags := cmd.Flags()
	bind := explicitBind(options)
	if flags.Changed("port") && (bind == nil || bind.Port() == "") && options.Port != running.Port {
		return true
	}
	if flags.Changed("local") && options.Local != running.Local {
		return true
	}
	if flags.Changed("public-url") && options.Public != running.Public {
		return true
	}
	if flags.Changed("tailnet-https") && options.TailnetHTTPS != running.TailnetHTTPS {
		return true
	}
	return flags.Changed("allow") && !options.SameAllow(running)
}

func webSelectionConflict(options, running webui.Options, selection webSelection) bool {
	if selection.BindURL != nil && options.BindURL != running.BindURL {
		return true
	}
	return selection.NoAuth != nil && !sameAuthOverride(options, running)
}

func checkDetachedUpgrade(cmd *cobra.Command, manifest webui.Manifest, projectRoot string) bool {
	dist := detachedWebDist(manifest, projectRoot)
	if staleGateway(manifest, dist) {
		if err := detachedReplaceable(manifest); err != nil {
			_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
			return false
		}
		return true
	}
	if stuckGateway(manifest, dist) {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), replaceByHand(manifest))
	}
	return false
}

func prepareDetachedLaunch(manifest webui.Manifest, manifestErr error, options webui.Options, projectRoot string, rotate, upgrade, restore bool) (gatewayLaunch, error) {
	// Everything the new gateway needs is checked while the old one
	// still serves.
	var recorded *webui.Manifest
	if manifestErr == nil && (rotate || upgrade || restore) {
		recorded = &manifest
	}
	launch, err := prepareGateway(recorded, options, projectRoot)
	if err != nil && upgrade {
		return gatewayLaunch{}, fmt.Errorf("albedo web is still running the older build: %w", err)
	}
	return launch, err
}

func stopLiveGateway(cmd *cobra.Command, manifest webui.Manifest) error {
	// A gateway killed after the grace period has exited too, so its
	// replacement starts. One that may still serve keeps web.json.
	exited, err := stopGateway(cmd.Context(), manifest)
	if !exited {
		return err
	}
	if err != nil {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), err)
	}
	return nil
}

func removeStoredWebKey() error {
	// Revoke the stored key even when no running gateway uses it, so an old
	// link stays dead once sign-in returns.
	if err := os.Remove(webui.KeyPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

func launchDetachedWeb(ctx context.Context, manifest webui.Manifest, launch gatewayLaunch, restartLive bool) (webui.Manifest, error) {
	if restartLive {
		// This command stopped a working gateway: a failed start keeps its
		// settings for the next albedo web.
		return startReplacement(ctx, manifest, launch)
	}
	if err := startWebGateway(ctx, launch); err != nil {
		return webui.Manifest{}, err
	}
	return webui.ReadManifest(webui.ManifestPath())
}

// provenKeyless checks a live record that claims no sign-in before a new link
// revokes the key without restarting it. Only the gateway that wrote the
// record can say it does not hold the key: on an unproven record's word, the
// key could be deleted while a gateway that holds it keeps accepting it. A
// record that claims sign-in needs no check here, since its stop proves it.
func provenKeyless(manifest webui.Manifest) error {
	if manifest.NoAuth && !gatewayOwned(manifest) {
		return handStop(errUnprovenGateway, manifest)
	}
	return nil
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
var errUnprovenListener = errors.New("albedo web cannot prove that the listener in web.json is its gateway, so it printed no sign-in link")

// printRunningWebLinks prints the links of the gateway recorded in manifest.
// A keyed link goes only to a listener that proves it is that gateway, which
// a gateway in a terminal or under a service manager can do even though this
// command may not replace it.
func printRunningWebLinks(cmd *cobra.Command, deps Dependencies, manifest webui.Manifest, noOpen bool) error {
	urlOnly, _ := cmd.Flags().GetBool("print-url")
	if manifest.NoAuth && !urlOnly {
		return printWebLinks(cmd, deps, "", manifest, noOpen)
	}
	if !webui.ProveGatewayContext(cmd.Context(), manifest) {
		return handStop(errUnprovenListener, manifest)
	}
	var key []byte
	if !manifest.NoAuth {
		var err error
		key, err = os.ReadFile(webui.KeyPath())
		if err != nil {
			return err
		}
	}
	if urlOnly {
		listener, err := url.Parse(manifest.URL)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), webui.LaunchLink(listener, string(key)))
		return err
	}
	return printWebLinks(cmd, deps, string(key), manifest, noOpen)
}

// serveArgs is the command line that starts this server in the background, so
// the child reaches the same networks and prints the same origin. A recorded
// origin that no longer parses is left out, rather than handed to the child to
// reject.
func serveArgs(options webui.Options) []string {
	args := append([]string{"--serve"}, webGatewayArgs(options)...)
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
		_, _ = fmt.Fprintf(cmd.ErrOrStderr(), "could not remove the tailscale serve handler: %v\n", err)
	}
}

// webDestination is one address a gateway is reached at.
type webDestination struct {
	origin *url.URL
	// kind is where it is printed: "main", "tailnet" or "network".
	kind string
	// reachable is an address another device can use, worth a QR code.
	reachable bool
}

// webDestinations lists where the gateway in manifest is reached: its main
// origin (the public one, else the listener), its tailnet name, and its
// network addresses. It also returns the listener itself.
func webDestinations(manifest webui.Manifest) (*url.URL, []webDestination, error) {
	listener, err := url.Parse(manifest.URL)
	if err != nil {
		return nil, nil, err
	}
	public := manifest.PublicOrigin()
	destinations := []webDestination{{origin: listener, kind: "main"}}
	if public != nil {
		destinations[0] = webDestination{origin: public, kind: "main", reachable: true}
	}
	// A public origin on the tailnet's own name is this machine over https;
	// its direct http links would only lose the secure origin
	// (notifications, clipboard).
	tailnetPublic := public != nil && slices.Contains(manifest.Names, public.Hostname())
	if len(manifest.Names) > 0 && !tailnetPublic {
		destinations = append(destinations, webDestination{origin: webui.HTTPOrigin(manifest.Names[0], manifest.Port), kind: "tailnet", reachable: true})
	}
	for _, address := range manifest.Addresses {
		if tailnetPublic && webui.TailscaleNetwork.Contains(net.ParseIP(address)) {
			continue
		}
		destinations = append(destinations, webDestination{origin: webui.HTTPOrigin(address, manifest.Port), kind: "network", reachable: true})
	}
	return listener, destinations, nil
}

// proveDestination reports whether origin reaches the gateway in manifest.
// Tests replace it.
var proveDestination = webui.ProveAt

// proveDestinations checks every origin at once, each within the identity
// client's short timeout, so the command waits for the slowest check only.
func proveDestinations(manifest webui.Manifest, origins []*url.URL) map[string]bool {
	proven := make([]bool, len(origins))
	var wait sync.WaitGroup
	for i, origin := range origins {
		wait.Go(func() { proven[i] = proveDestination(manifest, origin) })
	}
	wait.Wait()
	out := map[string]bool{}
	for i, origin := range origins {
		out[origin.String()] = proven[i]
	}
	return out
}

// webLine is one printed link.
type webLine struct {
	kind, link string
}

// webLinks is what printWebLinks prints, opens and draws.
type webLinks struct {
	// direct is the signed link to the listener, printed when another
	// link had to go without the key; empty otherwise.
	direct string
	// open is the link the browser opens.
	open string
	// qr is the link drawn as a QR code, empty for none.
	qr    string
	lines []webLine
}

// planWebLinks decides each link. A link carries the key only when its own
// address proved it reaches this gateway, so a proxy pointing at another
// backend never receives it. Unproven addresses are still printed, without
// the key, with the signed direct link beside them. The browser opens the
// main link when it is proven and the direct link otherwise; the QR code
// shows the first proven link another device can reach, or nothing. Without a
// key, nothing needs proof.
func planWebLinks(key string, listener *url.URL, destinations []webDestination, proven func(*url.URL) bool) (webLinks, error) {
	signed := func(origin *url.URL) bool { return key == "" || proven(origin) }
	if !signed(listener) {
		return webLinks{}, errUnprovenListener
	}
	var plan webLinks
	unproven := false
	for _, destination := range destinations {
		link := webui.LaunchLink(destination.origin, "")
		if signed(destination.origin) {
			link = webui.LaunchLink(destination.origin, key)
			if destination.reachable && plan.qr == "" {
				plan.qr = link
			}
		} else {
			unproven = true
		}
		plan.lines = append(plan.lines, webLine{kind: destination.kind, link: link})
	}
	direct := webui.LaunchLink(listener, key)
	if unproven {
		plan.direct = direct
	}
	plan.open = plan.lines[0].link
	if !signed(destinations[0].origin) {
		plan.open = direct
	}
	return plan, nil
}

// printWebLinks prints the link that signs this machine in, the links other
// devices reach the server by, and a QR code of the first of those that
// proved it reaches this gateway.
func printWebLinks(cmd *cobra.Command, deps Dependencies, key string, manifest webui.Manifest, noOpen bool) error {
	out := cmd.OutOrStdout()
	listener, destinations, err := webDestinations(manifest)
	if err != nil {
		return err
	}
	proven := map[string]bool{}
	if key != "" {
		origins := []*url.URL{listener}
		for _, destination := range destinations {
			origins = append(origins, destination.origin)
		}
		proven = proveDestinations(manifest, origins)
	}
	plan, err := planWebLinks(key, listener, destinations, func(origin *url.URL) bool { return proven[origin.String()] })
	if err != nil {
		return err
	}
	for _, line := range plan.lines {
		switch line.kind {
		case "main":
			if _, err := fmt.Fprintf(out, "Albedo web is serving at %s\n", line.link); err != nil {
				return err
			}
		case "tailnet":
			_, _ = fmt.Fprintf(out, "  on your tailnet: %s\n", line.link)
		default:
			_, _ = fmt.Fprintf(out, "  on the network: %s\n", line.link)
		}
	}
	if plan.direct != "" {
		_, _ = fmt.Fprintf(out, "Links without a key could not be checked as this gateway. Sign in from the direct link: %s\n", plan.direct)
	}
	if plan.qr != "" {
		if code := terminalQR(out, plan.qr); code != "" {
			_, _ = fmt.Fprintf(out, "\n%s", code)
		}
	}
	if !noOpen && deps.Terminal != nil && deps.Terminal.OpenBrowser != nil {
		deps.Terminal.OpenBrowser(plan.open)
	}
	return nil
}
