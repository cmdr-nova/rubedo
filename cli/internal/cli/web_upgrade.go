package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"

	"albedo/cli/internal/component"
	"albedo/cli/internal/config"
	"albedo/cli/internal/loginservice"
	"albedo/cli/internal/webui"
)

// A running gateway keeps the binary it started from but reads the web files
// from disk, so after an upgrade it serves the new page without the tags and
// headers the new page expects. A detached gateway that records another build
// or another web files directory in web.json is replaced with the same
// options instead of reused.
//
// A replacement is automatic, so it must not do what the user did not choose:
// it signals only a detached gateway that proves it owns web.json, it checks
// what the new gateway needs before the old one stops, it keeps the bound
// port, and it does not carry a no-sign-in choice the old gateway only used on
// loopback onto a wider listener.

// gatewayExecutable is the albedo-web a detached gateway runs: this process
// when it is albedo-web, and otherwise albedo-web of this installation. Tests
// replace it.
var gatewayExecutable = func() (string, error) {
	self, err := os.Executable()
	if err == nil && filepath.Base(self) == "albedo-web" {
		return self, nil
	}
	return component.Path("web")
}

// webBuild identifies the executable a gateway started now runs, which it
// records in web.json. It is empty when that file cannot be read, and then
// nothing is replaced. Tests replace it.
var webBuild = sync.OnceValue(func() string {
	path, err := gatewayExecutable()
	if err != nil {
		return ""
	}
	return webui.ExecutableBuild(path)
})

// gatewayLaunch is a detached gateway to start: the executable, its command
// line, and the web files directory it serves (ALBEDO_WEB_DIST).
type gatewayLaunch struct {
	Executable string
	Args       []string
	WebDist    string
}

// startWebGateway starts a detached gateway and returns once it serves.
// Tests replace it.
var startWebGateway = func(ctx context.Context, launch gatewayLaunch) error {
	var env []string
	if launch.WebDist != "" {
		env = append(env, "ALBEDO_WEB_DIST="+launch.WebDist)
	}
	return startExecutable(ctx, launch.Executable, launch.Args, env, filepath.Join(config.HomeDir(), "web.log"), func(pid int) bool {
		manifest, _ := webui.ReadManifest(webui.ManifestPath())
		return manifest.PID == pid && webui.ManifestAliveContext(ctx, manifest)
	})
}

// prepareGateway resolves and checks what a detached gateway with options
// needs: the listener, the executable, and a web files directory with its
// page. A replacement calls it before the recorded gateway stops, so a missing
// piece leaves that gateway serving. recorded is the gateway being replaced or
// restored, or nil for a fresh start.
func prepareGateway(recorded *webui.Manifest, options webui.Options, projectRoot string) (gatewayLaunch, error) {
	if err := validateWebListener(options); err != nil {
		return gatewayLaunch{}, err
	}
	executable, err := gatewayExecutable()
	if err != nil {
		return gatewayLaunch{}, fmt.Errorf("cannot find albedo-web: %w", err)
	}
	if info, statErr := os.Stat(executable); statErr != nil || info.IsDir() {
		return gatewayLaunch{}, fmt.Errorf("cannot find albedo-web at %s", executable)
	}
	dist, err := selectWebDist(recorded, projectRoot)
	if err != nil {
		return gatewayLaunch{}, err
	}
	args := serveArgs(options)
	if recorded != nil {
		if port := replacementPort(*recorded, options); port != 0 {
			args = append(args, "--replace-port", strconv.Itoa(port))
		}
	}
	return gatewayLaunch{Executable: executable, Args: args, WebDist: dist}, nil
}

// selectWebDist is the web files directory a detached gateway started now
// serves, as an absolute path: ALBEDO_WEB_DIST from this shell, else the
// directory the recorded gateway served, else web/dist in the checkout. The
// first with an index.html wins. The staleness check, the launch, and the
// check after the start all use it, so they agree on which files are current.
func selectWebDist(recorded *webui.Manifest, projectRoot string) (string, error) {
	var candidates []string
	if dist := os.Getenv("ALBEDO_WEB_DIST"); dist != "" {
		candidates = append(candidates, dist)
	}
	// The recorded directory keeps a gateway started with ALBEDO_WEB_DIST
	// serving the same files when this shell does not set it.
	if recorded != nil && recorded.WebDist != "" {
		candidates = append(candidates, recorded.WebDist)
	}
	candidates = append(candidates, filepath.Join(projectRoot, "web", "dist"))
	for _, dist := range candidates {
		if info, err := os.Stat(filepath.Join(dist, "index.html")); err == nil && !info.IsDir() { //nolint:gosec // G703: ALBEDO_WEB_DIST is intentionally user-configured
			return absolutePath(dist), nil
		}
	}
	return "", fmt.Errorf("the web client is not built (%s has no index.html); set ALBEDO_WEB_DIST or run npm ci && npm run build in web/", strings.Join(candidates, ", "))
}

// detachedWebDist is the web files directory a restart of the recorded
// gateway would serve when this command starts it, and empty for a gateway a
// service manager starts with its own environment, or when no directory
// qualifies.
func detachedWebDist(manifest webui.Manifest, projectRoot string) string {
	if manifest.Mode != webui.LaunchDetached {
		return ""
	}
	dist, _ := selectWebDist(&manifest, projectRoot)
	return dist
}

func absolutePath(path string) string {
	if absolute, err := filepath.Abs(path); err == nil {
		return absolute
	}
	return path
}

// errReplaceByHand is a stale gateway that an automatic replacement must not
// signal: it cannot prove it is this home's detached gateway, or it runs in a
// terminal or under a service manager. Neither may albedo web --stop signal a
// gateway that cannot prove it, so the user stops it where it runs.
var errReplaceByHand = errors.New("albedo web is running an older build that this command cannot replace")

// upgradeTarget names what a restart brings a gateway up to: this build and,
// for a gateway this command starts, the web files directory dist. An empty
// dist leaves the directory to the gateway's launcher.
func upgradeTarget(dist string) string {
	build := webBuild()
	if build == "" || dist == "" {
		return build
	}
	return build + "\n" + dist
}

// outdated reports whether a gateway runs another build than this one, or
// serves another web files directory than dist. An update can change only the
// web files. A gateway that recorded no directory, or an empty dist, proves
// nothing about the files.
func outdated(manifest webui.Manifest, dist string) bool {
	build := webBuild()
	return manifest.RunsOtherBuild(build) || build != "" && dist != "" && manifest.WebDist != "" && manifest.WebDist != dist
}

// staleGateway reports whether a live gateway differs from what a restart
// would start (outdated). A gateway that one restart already failed to bring
// up to the same target is not stale again: restarting it would repeat the
// failure.
func staleGateway(manifest webui.Manifest, dist string) bool {
	return outdated(manifest, dist) && manifest.FailedUpgrade != upgradeTarget(dist)
}

// stuckGateway reports whether a restart already failed to bring the live
// gateway up to the same target.
func stuckGateway(manifest webui.Manifest, dist string) bool {
	return webBuild() != "" && manifest.FailedUpgrade == upgradeTarget(dist) && outdated(manifest, dist)
}

// gatewayOwned reports whether the process recorded in manifest is this home's
// gateway: the listener answers the manifest's challenge for the recorded
// process, and on Linux the process runs albedo-web. Tests replace it.
var gatewayOwned = func(manifest webui.Manifest) bool {
	return webui.ProveGateway(manifest) && processRunsGateway(manifest.PID)
}

// processRunsGateway reports whether pid runs an albedo-web
// (processRunsImage).
func processRunsGateway(pid int) bool { return processRunsImage(pid, gatewayImage) }

// processRunsImage reads the executable of pid where /proc shows it. A
// process whose executable cannot be read passes, since the proof over HTTP
// already named it.
func processRunsImage(pid int, image func(string) bool) bool {
	if runtime.GOOS != "linux" {
		return true
	}
	target, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "exe"))
	if err != nil {
		return true
	}
	return image(target)
}

// gatewayImage reports whether an executable path, as /proc reports it, is an
// albedo-web. An upgrade replaces the file, which /proc then names with a
// " (deleted)" suffix, and Nix wraps the binary as .albedo-web-wrapped.
func gatewayImage(target string) bool {
	return strings.Contains(filepath.Base(target), "albedo-web")
}

// detachedReplaceable decides whether a live stale gateway may be stopped and
// started again by this command. Only a detached gateway that proves it owns
// web.json may be: a foreground one belongs to its terminal or service
// manager, and a process that cannot prove it is the gateway may be an
// unrelated program that took the recorded PID and port.
func detachedReplaceable(manifest webui.Manifest) error {
	if manifest.Mode != webui.LaunchDetached || !gatewayOwned(manifest) {
		return handStop(errReplaceByHand, manifest)
	}
	return nil
}

// replaceByHand is how the user replaces a stale gateway that a restart
// already failed to bring up: --stop for a detached gateway that proves
// itself, and the hand procedure otherwise.
func replaceByHand(manifest webui.Manifest) error {
	if err := detachedReplaceable(manifest); err != nil {
		return err
	}
	return fmt.Errorf("%w; run albedo web --stop, then albedo web", errReplaceByHand)
}

// replacementPort is the port a gateway started in place of recorded binds
// when it restarts the same listener on any free port: the port the recorded
// gateway took, so links that point at it keep working. It is 0 otherwise. The
// bind URL keeps asking for port 0, so web.json still matches the selection in
// web.toml, and a fresh start asks for any free port.
func replacementPort(recorded webui.Manifest, options webui.Options) int {
	bind := explicitBind(options)
	if bind == nil || bind.Port() != "0" || options.BindURL != recorded.BindURL {
		return 0
	}
	return recorded.Port
}

// limitRecordedNoAuth drops a recorded no-sign-in choice when the recorded
// gateway only served loopback and the relaunch may listen beyond it. A
// gateway started with automatic binding while Tailscale was down serves
// loopback with the same recorded options it would use on the tailnet, so the
// recorded options alone do not show whether no-sign-in was chosen for a wider
// listener. A record from before the gateway noted its listener counts as
// loopback only. A no-sign-in selection this command makes still wins.
func limitRecordedNoAuth(recorded webui.Manifest, options *webui.Options, selection webSelection) {
	if selection.NoAuth != nil || !explicitlyKeyless(*options) || loopbackOnly(*options) || recorded.ServedBeyondLoopback() {
		return
	}
	options.NoAuthOverride = nil
}

// replacementOptions is what an automatic replacement of a recorded gateway
// starts with: its options, without a no-sign-in choice it only used on
// loopback when the replacement may listen beyond it. prepareGateway keeps
// the bound port (replacementPort).
func replacementOptions(recorded webui.Manifest) webui.Options {
	options := recorded.Options
	limitRecordedNoAuth(recorded, &options, webSelection{})
	return options
}

// replaceDetached stops the recorded gateway and starts launch in its place
// once the old gateway is known to have exited, killed or not. A gateway that
// may still serve keeps its record. When the replacement does not come up, it
// writes the recorded gateway back as one to restore, so the next albedo web
// starts it with its options, and says that the gateway is down.
func replaceDetached(ctx context.Context, recorded webui.Manifest, launch gatewayLaunch) error {
	if exited, err := stopGateway(ctx, recorded); !exited {
		return err
	}
	_, err := startReplacement(ctx, recorded, launch)
	return err
}

func startReplacement(ctx context.Context, recorded webui.Manifest, launch gatewayLaunch) (webui.Manifest, error) {
	err := startWebGateway(ctx, launch)
	var replacement webui.Manifest
	if err == nil {
		replacement, err = webui.ReadManifest(webui.ManifestPath())
	}
	if err != nil {
		restore := recorded
		restore.PID, restore.Restore = 0, true
		if writeErr := webui.WriteManifest(webui.ManifestPath(), restore); writeErr != nil {
			err = errors.Join(err, fmt.Errorf("could not keep its settings: %w", writeErr))
		}
		return webui.Manifest{}, fmt.Errorf("albedo web is down: it was stopped to start another build, and the replacement did not start: %w. Run albedo web to start it again with its previous settings", err)
	}
	return replacement, checkUpgraded(replacement, launch.WebDist, "albedo web --stop, then albedo web")
}

// checkUpgraded reports an error when a gateway restarted to run this build
// and serve dist records another build or directory. It marks the gateway so
// later commands do not repeat the restart, and names what to run by hand. An
// empty dist checks the build only.
func checkUpgraded(replacement webui.Manifest, dist, byHand string) error {
	if webBuild() == "" || !outdated(replacement, dist) {
		return nil
	}
	replacement.FailedUpgrade = upgradeTarget(dist)
	if err := webui.WriteManifest(webui.ManifestPath(), replacement); err != nil {
		return fmt.Errorf("albedo web restarted but still runs another build, and web.json could not record it: %w", err)
	}
	return fmt.Errorf("albedo web restarted but still runs another build; run %s", byHand)
}

// serviceByHand is what restarts a CLI login service gateway by hand.
func serviceByHand(unit loginservice.WebUnit) string {
	if loginservice.UsesLaunchd() {
		return "launchctl kickstart -k gui/" + strconv.Itoa(os.Getuid()) + "/" + unit.Name()
	}
	return "systemctl --user daemon-reload && systemctl --user restart " + unit.Name()
}

// restartStaleService restarts a CLI login service whose gateway runs another
// build, after checking that the loaded definition starts this installation
// and that it will not carry a no-sign-in choice onto a wider listener, and
// checks that the restart brought up this build.
func restartStaleService(ctx context.Context, unit loginservice.WebUnit, manifest webui.Manifest) error {
	if err := prepareServiceRestart(ctx, unit, manifest); err != nil {
		return err
	}
	replacement, err := restartService(ctx, unit)
	if err != nil {
		return err
	}
	return checkUpgraded(replacement, "", serviceByHand(unit))
}

// restartService stops and starts a CLI login service and waits for the
// manifest of the gateway it brings up.
func restartService(ctx context.Context, unit loginservice.WebUnit) (webui.Manifest, error) {
	if err := unit.Stop(ctx); err != nil {
		return webui.Manifest{}, err
	}
	if err := unit.Start(ctx); err != nil {
		return webui.Manifest{}, err
	}
	return waitWebManifest(ctx)
}

// prepareServiceRestart checks a CLI login service before a restart for a
// build difference. The manager may still run a definition older than the file
// (a refresh whose daemon-reload failed), and restarting that would start the
// old build again. The saved options are guarded like a detached replacement.
func prepareServiceRestart(ctx context.Context, unit loginservice.WebUnit, manifest webui.Manifest) error {
	starts, err := unit.LoadedStartsThisInstallation(ctx)
	if err != nil {
		return err
	}
	if !starts {
		manifest.FailedUpgrade = upgradeTarget("")
		_ = webui.WriteManifest(webui.ManifestPath(), manifest)
		return fmt.Errorf("%s still runs another build's definition; run %s", unit.Name(), serviceByHand(unit))
	}
	saved, err := installedWebOptions(unit)
	if err != nil {
		return err
	}
	guarded := saved
	limitRecordedNoAuth(manifest, &guarded, webSelection{})
	if sameAuthOverride(saved, guarded) {
		return nil
	}
	return unit.Refresh(ctx, serviceArgs(guarded)...)
}

// serviceArgs is the command line a CLI login service starts the gateway with.
func serviceArgs(options webui.Options) []string {
	args := webGatewayArgs(options)
	if options.Local {
		args = append(args, "--local")
	}
	for _, network := range options.Allow {
		args = append(args, "--allow", network)
	}
	return args
}

// ReplaceStaleWeb restarts a running gateway from another build, for a client
// that has just restarted the daemon after an upgrade. It reports whether it
// restarted one. It leaves alone a gateway of this build, a service another
// tool declares (that tool restarts it when its package changes), a CLI
// service that starts a different installation, and a gateway that another
// albedo web command is changing. A gateway it may not signal is left running
// and reported as errReplaceByHand.
func ReplaceStaleWeb(ctx context.Context, projectRoot string) (bool, error) {
	lock, err := serverLock("web-control")
	if err != nil {
		return false, nil
	}
	defer func() { _ = lock.Close() }()
	manifest, err := webui.ReadManifest(webui.ManifestPath())
	if err != nil || !webui.ManifestAliveContext(ctx, manifest) || !staleGateway(manifest, detachedWebDist(manifest, projectRoot)) {
		return false, nil
	}
	unit, err := loginservice.FindWebForControl(ctx, config.HomeDir())
	if err != nil {
		return false, err
	}
	switch {
	case unit.Declared:
		return false, nil
	case unit.Registered():
		if !unit.StartsThisInstallation() || manifest.Mode == webui.LaunchDetached || manifest.Mode == webui.LaunchForeground {
			return false, nil
		}
		err = restartStaleService(ctx, unit, manifest)
		return err == nil, err
	}
	if err = detachedReplaceable(manifest); err != nil {
		return false, err
	}
	launch, err := prepareGateway(&manifest, replacementOptions(manifest), projectRoot)
	if err != nil {
		return false, fmt.Errorf("albedo web is still running the older build: %w", err)
	}
	err = replaceDetached(ctx, manifest, launch)
	return err == nil, err
}
