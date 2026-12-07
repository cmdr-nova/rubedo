package entrypoint

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

// The daemon hashes its own running tree with the same recipe; the shared
// fixture in apps/albedo/test/fixtures/build-digest pins both implementations together.
func TestDigestTreeMatchesTheSharedFixture(t *testing.T) {
	fixture := filepath.Join("..", "..", "..", "apps", "albedo", "test", "fixtures", "build-digest")
	//nolint:gosec // G304: reads checked-in build-digest fixture at fixed relative path
	expected, err := os.ReadFile(filepath.Join(fixture, "expected.txt"))
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.SplitSeq(strings.TrimSpace(string(expected)), "\n") {
		fields := strings.Fields(line)
		t.Run(fields[0], func(t *testing.T) {
			if got := digestTree(filepath.Join(fixture, fields[0], "albedo")); got != fields[1] {
				t.Fatalf("digest = %q, want %q", got, fields[1])
			}
		})
	}
}

// An unreadable path must fail the whole digest rather than hash a subset the
// daemon would hash differently.
func TestDigestTreeFailsClosedOnUnreadablePaths(t *testing.T) {
	root := filepath.Join(t.TempDir(), "albedo")
	write(t, filepath.Join(root, "ebin", "readable.beam"), "readable")
	sealed := filepath.Join(root, "ebin", "sealed.beam")
	write(t, sealed, "sealed")
	if err := os.Chmod(sealed, 0o000); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(sealed, 0o600) })
	if got := digestTree(root); got != "" {
		t.Fatalf("digestTree(unreadable) = %q, want empty", got)
	}
}

func TestDigestTreeUsesOnlyValidSealedIdentities(t *testing.T) {
	root := filepath.Join(t.TempDir(), "albedo")
	beam := filepath.Join(root, "ebin", "module.beam")
	write(t, beam, "original beam")
	want := digestTree(root)
	write(t, filepath.Join(root, ".build-digest"), strings.Repeat("0", 64)+"\n")
	if got := digestTree(root); got != want {
		t.Fatalf("old seal accepted: %q", got)
	}
	sidecar := filepath.Join(root, ".build-digest-v2")
	write(t, sidecar, want+"\n")
	write(t, beam, "a mutable copy must discard its seal")
	if got := digestTree(root); got != want {
		t.Fatalf("sealed identity = %q, want %q", got, want)
	}
	for _, malformed := range []string{want, want + "\nextra", "z" + want[1:] + "\n", strings.ToUpper(want) + "\n"} {
		write(t, sidecar, malformed)
		if got := digestTree(root); got == want || got == "" {
			t.Fatalf("malformed sidecar %q did not fall back to the changed tree: %q", malformed, got)
		}
	}
}

func TestAppDirRecognizesTheKnownLayouts(t *testing.T) {
	root := filepath.Join(t.TempDir(), "albedo")

	packaged := filepath.Join(root, "pkg")
	write(t, filepath.Join(packaged, "bin", "albedo-daemon"), "#!/bin/sh\n")
	write(t, filepath.Join(packaged, "lib", "albedo", "albedo", "ebin", "m.beam"), "beam")
	if got := appDir(filepath.Join(packaged, "bin", "albedo-daemon")); got != filepath.Join(packaged, "lib", "albedo", "albedo") {
		t.Fatalf("packaged wrapper: appDir = %q", got)
	}

	application := filepath.Join(root, "app")
	write(t, filepath.Join(application, "priv", "bin", "albedo-daemon"), "#!/bin/sh\n")
	write(t, filepath.Join(application, "ebin", "m.beam"), "beam")
	if got := appDir(filepath.Join(application, "priv", "bin", "albedo-daemon")); got != application {
		t.Fatalf("in-application bootstrap: appDir = %q", got)
	}

	checkout := filepath.Join(root, "checkout")
	write(t, filepath.Join(checkout, "apps", "albedo", "priv", "bin", "albedo-daemon"), "#!/bin/sh\n")
	dev := filepath.Join(checkout, "apps", "albedo", "build", "dev", "erlang", "albedo")
	write(t, filepath.Join(dev, "ebin", "m.beam"), "beam")
	if got := appDir(filepath.Join(checkout, "apps", "albedo", "priv", "bin", "albedo-daemon")); got != dev {
		t.Fatalf("checkout bootstrap: appDir = %q", got)
	}

	// A test snapshot launcher names no recognizable layout and compares by
	// label alone.
	snapshot := filepath.Join(root, "snapshot")
	write(t, filepath.Join(snapshot, "albedo-daemon"), "#!/bin/sh\n")
	write(t, filepath.Join(snapshot, "albedo", "ebin", "m.beam"), "beam")
	if got := appDir(filepath.Join(snapshot, "albedo-daemon")); got != "" {
		t.Fatalf("snapshot launcher: appDir = %q, want empty", got)
	}
}

func TestSelectedBuildLabelsAndDigestsTheCandidate(t *testing.T) {
	checkout := t.TempDir()
	write(t, filepath.Join(checkout, "apps", "albedo", "priv", "bin", "albedo-daemon"), "#!/bin/sh\n")
	write(t, filepath.Join(checkout, "apps", "albedo", "build", "dev", "erlang", "albedo", "ebin", "m.beam"), "beam")
	t.Setenv("ALBEDO_BUILD", "")
	t.Setenv("ALBEDO_DAEMON", "")

	identity := selectedBuild(checkout)
	if identity.Build != "" {
		t.Fatalf("unlabeled candidate carried a label: %q", identity.Build)
	}
	if want := digestTree(filepath.Join(checkout, "apps", "albedo", "build", "dev", "erlang", "albedo")); identity.Digest != want {
		t.Fatalf("candidate digest = %q, want the derived tree's %q", identity.Digest, want)
	}

	// A candidate whose layout is unrecognized reports no digest.
	snapshot := filepath.Join(checkout, "snapshot")
	write(t, filepath.Join(snapshot, "albedo-daemon"), "#!/bin/sh\n")
	t.Setenv("ALBEDO_DAEMON", filepath.Join(snapshot, "albedo-daemon"))
	identity = selectedBuild(checkout)
	if identity.Digest != "" {
		t.Fatalf("snapshot digest = %q, want empty", identity.Digest)
	}
	if identity.Build == "" {
		t.Fatal("ALBEDO_DAEMON path did not become the label")
	}
}
