package entrypoint

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"syscall"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/localdaemon"
)

// selectedBuild describes the daemon executable this CLI would launch. The
// label comes from ALBEDO_BUILD, or from the resolved ALBEDO_DAEMON path; the
// digest hashes the candidate's OTP application directory when its layout is
// recognizable (see appDir). A part that cannot be determined stays empty.
func selectedBuild(projectRoot string) daemon.BuildIdentity {
	identity := daemon.BuildIdentity{Build: os.Getenv("ALBEDO_BUILD")}
	candidate := os.Getenv("ALBEDO_DAEMON")
	if identity.Build == "" && candidate != "" {
		identity.Build, _ = filepath.EvalSymlinks(candidate)
	}
	if candidate == "" && projectRoot != "" {
		candidate = filepath.Join(projectRoot, "apps", "albedo", "priv", "bin", "albedo-daemon")
	}
	if resolved, err := filepath.EvalSymlinks(candidate); err == nil {
		if appDir := appDir(resolved); appDir != "" {
			identity.Digest = digestTree(appDir)
		}
	}
	return identity
}

// appDir derives the OTP application directory (holding ebin and priv) that a
// daemon executable runs from. Three layouts are recognized: a packaged
// wrapper at <package>/bin/albedo-daemon with its code at
// <package>/lib/albedo/albedo, a bootstrap inside an application directory at
// <app>/priv/bin/albedo-daemon, and a source checkout bootstrap at
// <root>/apps/albedo/priv/bin/albedo-daemon whose code gleam builds under
// <root>/apps/albedo/build/dev/erlang/albedo. Anything else, such as a test snapshot
// launcher, stays unrecognized and compares by label alone.
func appDir(executable string) string {
	packaged := filepath.Join(filepath.Dir(executable), "..", "lib", "albedo", "albedo")
	if hasEbin(packaged) {
		return packaged
	}
	if filepath.Base(executable) != "albedo-daemon" {
		return ""
	}
	bin := filepath.Dir(executable)
	if filepath.Base(bin) != "bin" || filepath.Base(filepath.Dir(bin)) != "priv" {
		return ""
	}
	root := filepath.Dir(filepath.Dir(bin))
	if hasEbin(root) {
		return root
	}
	dev := filepath.Join(root, "build", "dev", "erlang", "albedo")
	if hasEbin(dev) {
		return dev
	}
	return ""
}

func hasEbin(dir string) bool {
	info, err := fs.Stat(os.DirFS(filepath.Clean(dir)), "ebin")
	return err == nil && info.IsDir()
}

// digestTree reads a sealed build identity or hashes a mutable tree the way
// the daemon hashes its own running tree (build_digest in
// apps/albedo/src/albedo/lifecycle/build_identity.gleam): sha256 over the sorted relative
// paths and bytes of every regular file under each sibling app's ebin/ and priv/, symlinks
// followed. An unreadable path fails the whole digest, the call the daemon's
// walker makes too, and the shared fixture in apps/albedo/test/fixtures/build-digest pins
// both implementations to one constant.
func digestTree(appDir string) string {
	if digest := localdaemon.SealedBuildDigest(appDir); digest != "" {
		return digest
	}
	if !hasEbin(appDir) {
		return ""
	}
	output := filepath.Dir(appDir)
	paths, ok := collectBuildTreePaths(output)
	if !ok {
		return ""
	}
	slices.Sort(paths)
	return hashTreeFiles(output, paths)
}

func collectBuildTreePaths(output string) ([]string, bool) {
	entries, err := os.ReadDir(output)
	if err != nil {
		return nil, false
	}
	var paths []string
	applications := 0
	for _, entry := range entries {
		appPaths, isApp, err := collectAppPaths(output, entry.Name())
		if err != nil {
			return nil, false
		}
		if !isApp {
			continue
		}
		applications++
		paths = append(paths, appPaths...)
	}
	if applications == 0 {
		return nil, false
	}
	return paths, true
}

func collectAppPaths(output, appName string) ([]string, bool, error) {
	app := filepath.Join(output, appName)
	files := os.DirFS(app)
	info, err := fs.Stat(files, "ebin")
	if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	if !info.IsDir() {
		return nil, false, nil
	}
	var paths []string
	for _, sub := range []string{"ebin", "priv"} {
		subInfo, subErr := fs.Stat(files, sub)
		if errors.Is(subErr, fs.ErrNotExist) {
			continue
		}
		if subErr != nil {
			return nil, false, subErr
		}
		if !subInfo.IsDir() {
			continue
		}
		paths, subErr = appendTreePaths(paths, filepath.Join(app, sub), appName+"/"+sub, 0)
		if subErr != nil {
			return nil, false, subErr
		}
	}
	return paths, true, nil
}

func hashTreeFiles(output string, paths []string) string {
	hasher := sha256.New()
	// One buffer for every file: io.Copy from an *os.File allocates its own
	// for each, and a build tree has hundreds.
	buf := make([]byte, 32*1024)
	for _, rel := range paths {
		hasher.Write([]byte(rel))
		//nolint:gosec // G304: opens discovered build tree files under output directory
		file, err := os.Open(filepath.Join(output, rel))
		if err != nil {
			return ""
		}
		_, err = io.CopyBuffer(hasher, struct{ io.Reader }{file}, buf)
		_ = file.Close()
		if err != nil {
			return ""
		}
	}
	return hex.EncodeToString(hasher.Sum(nil))
}

func appendTreePaths(paths []string, dir, rel string, depth int) ([]string, error) {
	if depth > 256 {
		return nil, errors.New("build tree exceeds 256 directory levels")
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		childRel := rel + "/" + entry.Name()
		if childRel == "albedo/priv/python/.venv" {
			continue
		}
		child := filepath.Join(dir, entry.Name())
		//nolint:gosec // G703: stats entries discovered by os.ReadDir while walking build tree
		info, err := os.Stat(child) // follows symlinks, like the daemon's walker
		if err != nil {
			return nil, err
		}
		switch {
		case info.IsDir():
			if paths, err = appendTreePaths(paths, child, childRel, depth+1); err != nil {
				return nil, err
			}
		case info.Mode().IsRegular():
			paths = append(paths, childRel)
		}
	}
	return paths, nil
}
