package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/url"
	"slices"
	"strconv"
	"strings"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/loginservice"
	"albedo/cli/internal/webui"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

func addWebGatewayFlags(flags *pflag.FlagSet) {
	flags.String("bind-url", "", "HTTP listener URL (http://IPv4-address[:port] or http://localhost[:port])")
	flags.Bool("no-auth", false, "allow access without a browser sign-in key")
}

type webSelection struct{ config.WebGateway }

func webGatewaySelection(cmd *cobra.Command, useAmbient bool) (webSelection, error) {
	settings, err := config.ReadWebGateway(cmd.Flags(), useAmbient)
	if err != nil {
		return webSelection{}, err
	}
	if settings.BindURL != nil && *settings.BindURL != "" {
		bind, err := webui.ParseBindURL(*settings.BindURL)
		if err != nil {
			return webSelection{}, err
		}
		*settings.BindURL = bind.String()
	}
	return webSelection{settings}, nil
}

func (s webSelection) apply(options *webui.Options) {
	if s.BindURL != nil {
		options.BindURL = *s.BindURL
	}
	if s.NoAuth != nil {
		options.NoAuthOverride = s.NoAuth
	}
}

// webGatewayArgs starts every launched gateway's command line: no browser,
// its port, and its bind and sign-in overrides. Each launch mode adds its
// networks after these.
func webGatewayArgs(options webui.Options) []string {
	args := []string{"--no-open", "--port", strconv.Itoa(options.Port)}
	if options.BindURL != "" {
		args = append(args, "--bind-url="+options.BindURL)
	}
	if options.NoAuthOverride != nil {
		args = append(args, "--no-auth="+strconv.FormatBool(*options.NoAuthOverride))
	}
	return args
}

func webListenerFlagsChanged(cmd *cobra.Command) bool {
	for _, name := range []string{"local", "port", "allow", "public-url", "tailnet-https", "bind-url", "no-auth"} {
		if cmd.Flags().Changed(name) {
			return true
		}
	}
	return false
}

func installedWebOptions(unit loginservice.WebUnit) (webui.Options, error) {
	var options webui.Options
	flags := pflag.NewFlagSet("installed web gateway", pflag.ContinueOnError)
	flags.Bool("no-open", false, "")
	flags.IntVar(&options.Port, "port", 4317, "")
	flags.BoolVar(&options.Local, "local", !unit.Registered(), "")
	flags.StringArrayVar(&options.Allow, "allow", nil, "")
	flags.StringVar(&options.BindURL, "bind-url", "", "")
	noAuth := flags.Bool("no-auth", false, "")
	if err := flags.Parse(unit.SavedOptions); err != nil {
		return webui.Options{}, fmt.Errorf("read installed web gateway options: %w", err)
	}
	if flags.Changed("no-auth") {
		options.NoAuthOverride = noAuth
	}
	return options, nil
}

func webWithoutAuth(bind string, options webui.Options) bool {
	if options.NoAuthOverride != nil {
		return *options.NoAuthOverride
	}
	return net.ParseIP(bind).IsLoopback() && options.Public == "" && !options.TailnetHTTPS
}

func sameAuthOverride(a, b webui.Options) bool {
	if a.NoAuthOverride == nil || b.NoAuthOverride == nil {
		return a.NoAuthOverride == b.NoAuthOverride
	}
	return *a.NoAuthOverride == *b.NoAuthOverride
}

func explicitlyKeyless(options webui.Options) bool {
	return options.NoAuthOverride != nil && *options.NoAuthOverride
}

// limitInheritedNoAuth drops a no-auth choice carried over from a previous
// gateway when this command changes where the gateway listens or publishes and
// the result reaches past loopback, so the default (sign-in off loopback)
// applies. A --no-auth on this command line, in the environment or web.toml
// still wins, and an unchanged listener keeps what it was given.
func limitInheritedNoAuth(previous webui.Options, options *webui.Options, selection webSelection) {
	if selection.NoAuth != nil || !explicitlyKeyless(*options) || loopbackOnly(*options) || sameExposure(previous, *options) {
		return
	}
	options.NoAuthOverride = nil
}

// loopbackOnly reports whether options can only listen on loopback and publish
// nothing. A gateway without --local or a loopback bind URL may share to the
// tailnet or the daemon's saved networks when it starts.
func loopbackOnly(options webui.Options) bool {
	if options.Public != "" || options.TailnetHTTPS {
		return false
	}
	if bind := explicitBind(options); bind != nil {
		return net.ParseIP(bind.Hostname()).IsLoopback()
	}
	return options.Local && len(options.Allow) == 0
}

func sameExposure(a, b webui.Options) bool {
	return a.BindURL == b.BindURL && a.Local == b.Local && a.SameAllow(b) &&
		a.Public == b.Public && a.TailnetHTTPS == b.TailnetHTTPS
}

// The caller canonicalizes BindURL when reading settings. Keep the URL's
// requested port in the manifest while Options.Port records the actual port.
func explicitBind(options webui.Options) *url.URL {
	bind, _ := webui.ParseBindURL(options.BindURL)
	return bind
}

func listenPort(options webui.Options) int {
	if bind := explicitBind(options); bind != nil && bind.Port() != "" {
		port, _ := strconv.Atoi(bind.Port())
		return port
	}
	return options.Port
}

func validateWebListener(options webui.Options) error {
	bind := explicitBind(options)
	if bind == nil {
		return nil
	}
	host := bind.Hostname()
	if options.Local && !net.ParseIP(host).IsLoopback() {
		return errors.New("--local requires a loopback web bind URL")
	}
	if options.TailnetHTTPS && host != "0.0.0.0" && host != "127.0.0.1" {
		return errors.New("--tailnet-https requires a listener on 127.0.0.1 or 0.0.0.0")
	}
	return nil
}

func configureWebAccess(cmd *cobra.Command, access *webui.Access, options webui.Options) (string, []string, []string, webui.Tailnet, error) {
	networks, err := parseAllowedNetworks(options.Allow)
	if err != nil {
		return "", nil, nil, webui.Tailnet{}, err
	}
	bind := "127.0.0.1"
	explicit := explicitBind(options)
	if explicit != nil {
		bind = explicit.Hostname()
	}
	explicitLoopback := explicit != nil && net.ParseIP(bind).IsLoopback()
	tailnet, onTailnet := detectWebTailnet(cmd.Context(), options, explicitLoopback)
	if explicitLoopback {
		access.Answer(bind)
		return bind, nil, nil, tailnet, nil
	}
	implicit := explicit == nil && len(networks) == 0 && onTailnet
	if implicit {
		networks = []*net.IPNet{webui.TailscaleNetwork}
	}
	addresses, err := resolveWebListenAddresses(bind, explicit, networks)
	if err != nil {
		return "", nil, nil, tailnet, err
	}
	addresses, err = applyWebAccessFilters(access, addresses, networks, implicit, options.Allow)
	if err != nil {
		return "", nil, nil, tailnet, err
	}
	if explicit == nil && len(addresses) > 0 {
		bind = "0.0.0.0"
	}
	names := applyWebTailnetNames(access, addresses, tailnet, onTailnet)
	return bind, addresses, names, tailnet, nil
}

func parseAllowedNetworks(allow []string) ([]*net.IPNet, error) {
	var networks []*net.IPNet
	for _, value := range allow {
		network, err := webui.ParseNetwork(value)
		if err != nil {
			return nil, err
		}
		networks = append(networks, network)
	}
	return networks, nil
}

func detectWebTailnet(ctx context.Context, options webui.Options, explicitLoopback bool) (webui.Tailnet, bool) {
	if options.Local || (explicitLoopback && !options.TailnetHTTPS) {
		return webui.Tailnet{}, false
	}
	return webui.CurrentTailnet(ctx)
}

func resolveWebListenAddresses(bind string, explicit *url.URL, networks []*net.IPNet) ([]string, error) {
	switch {
	case bind == "0.0.0.0" || explicit == nil && len(networks) != 0:
		machine, err := webui.NetworkAddresses()
		if err != nil {
			return nil, fmt.Errorf("cannot list this machine's network addresses: %w", err)
		}
		return machine, nil
	case explicit != nil:
		return []string{bind}, nil
	default:
		return nil, nil
	}
}

func applyWebAccessFilters(access *webui.Access, addresses []string, networks []*net.IPNet, implicit bool, allow []string) ([]string, error) {
	if len(networks) == 0 {
		access.Answer(addresses...)
		return addresses, nil
	}
	shared := access.Share(networks, addresses)
	if len(shared) == 0 && !implicit {
		return nil, fmt.Errorf("the web listener has no address in %s", strings.Join(allow, ", "))
	}
	return shared, nil
}

func applyWebTailnetNames(access *webui.Access, addresses []string, tailnet webui.Tailnet, onTailnet bool) []string {
	if !onTailnet {
		return nil
	}
	if !slices.ContainsFunc(addresses, func(address string) bool {
		return webui.TailscaleNetwork.Contains(net.ParseIP(address))
	}) {
		return nil
	}
	access.Answer(tailnet.Names...)
	return tailnet.Names
}

// listenWeb opens the gateway's listener. replacePort is the port a
// replacement takes in place of a bind URL's port 0 (replacementPort), and 0
// for any other start.
func listenWeb(ctx context.Context, bind string, options webui.Options, replacePort int) (net.Listener, error) {
	port := listenPort(options)
	if port == 0 && explicitBind(options) != nil {
		port = replacePort
	}
	var listenConfig net.ListenConfig
	// On systems that allow a wildcard and loopback socket on the same port,
	// the old loopback socket would shadow the new listener.
	if bind == "0.0.0.0" && port != 0 {
		probe, err := listenConfig.Listen(ctx, "tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
		if err != nil {
			return nil, fmt.Errorf("cannot listen on 127.0.0.1:%d, is another albedo web running? (use --port or --bind-url to pick another): %w", port, err)
		}
		_ = probe.Close()
	}
	network := "tcp"
	if options.BindURL != "" {
		network = "tcp4"
	}
	listener, err := listenConfig.Listen(ctx, network, net.JoinHostPort(bind, strconv.Itoa(port)))
	if err != nil {
		return nil, fmt.Errorf("cannot listen on %s:%d: %w", bind, port, err)
	}
	return listener, nil
}
