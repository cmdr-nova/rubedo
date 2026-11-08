// Declaration parsers and inode replacement races cannot be safely reproduced
// with a real daemon. These tests check the source authority boundary directly.
package loginservice

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func declaredUnitSample(t *testing.T, home string) []byte {
	t.Helper()
	data, err := os.ReadFile("testdata/home-manager/daemon.service")
	if err != nil {
		t.Fatal(err)
	}
	return []byte(strings.NewReplacer("@HOME@", strings.ReplaceAll(home, "%", "%%"), "@EXECUTABLE@", "/opt/albedo/bin/albedo", "@PATH@", "/usr/bin:/bin").Replace(string(data)))
}

func TestDeclarationRejectsAdditionalExecutionAndExpansion(t *testing.T) {
	unit := DaemonUnit{home: "/tmp/albedo-home"}
	sample := declaredUnitSample(t, unit.home)
	definition, err := unit.parseDeclaration(sample)
	if err != nil || definition.Executable != "/opt/albedo/bin/albedo" || definition.Environment["ALBEDO_HOME"] != unit.home {
		t.Fatalf("canonical declaration: %+v %v", definition, err)
	}
	for name, data := range map[string][]byte{
		"condition":             bytes.Replace(sample, []byte("[Service]"), []byte("[Service]\nExecCondition=/bin/true"), 1),
		"trigger":               append(bytes.Clone(sample), []byte("Also=other.service\n")...),
		"duplicate environment": bytes.Replace(sample, []byte("[Service]"), []byte("[Service]\nEnvironment=\"ALBEDO_HOME=/tmp/albedo-home\""), 1),
		"reset":                 bytes.Replace(sample, []byte("[Service]"), []byte("[Service]\nExecStart="), 1),
		"expanding command":     bytes.Replace(sample, []byte(`:"/opt/albedo/bin/albedo"`), []byte(`/opt/$PACKAGE/bin/albedo`), 1),
		"unsupported escape":    bytes.Replace(sample, []byte(`:"/opt/albedo/bin/albedo"`), []byte(`:"/opt/\x61lbedo/bin/albedo"`), 1),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := unit.parseDeclaration(data); err == nil {
				t.Fatal("unsupported source accepted")
			}
		})
	}
}

func TestDeclarationSnapshotDetectsIntermediateSameContentReplacement(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "target")
	if err := os.Mkdir(target, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(target, "unit"), []byte("same bytes"), 0600); err != nil {
		t.Fatal(err)
	}
	middle := filepath.Join(root, "middle")
	if err := os.Symlink(target, middle); err != nil {
		t.Fatal(err)
	}
	outer := filepath.Join(root, "outer")
	if err := os.Symlink(filepath.Join(middle, "unit"), outer); err != nil {
		t.Fatal(err)
	}
	unit := DaemonUnit{path: outer}
	snapshot, err := readDeclarationSnapshot(outer)
	if err != nil || !unit.DeclarationUnchanged(snapshot) {
		t.Fatalf("initial snapshot: %v", err)
	}
	if unit.Unchanged(snapshot.info, snapshot.data) {
		t.Fatal("snapshot conferred file mutation ownership")
	}
	replacement := filepath.Join(root, "replacement")
	if err = os.Symlink(target, replacement); err != nil {
		t.Fatal(err)
	}
	if err = os.Rename(replacement, middle); err != nil {
		t.Fatal(err)
	}
	if unit.DeclarationUnchanged(snapshot) {
		t.Fatal("intermediate link inode replacement was missed")
	}
	current, err := readDeclarationSnapshot(outer)
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Same(current) {
		t.Fatal("distinct observed chains compared equal")
	}
}

func TestDeclarationSnapshotBoundsReadsAndCycles(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "unit")
	if err := os.WriteFile(path, bytes.Repeat([]byte("x"), declarationLimit+1), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := readDeclarationSnapshot(path); err == nil {
		t.Fatal("oversized declaration accepted")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("unit", path); err != nil {
		t.Fatal(err)
	}
	if _, err := readDeclarationSnapshot(path); err == nil {
		t.Fatal("symlink cycle accepted")
	}
}

func TestDeclarationTreatsLogPathsAsRawValues(t *testing.T) {
	unit := DaemonUnit{home: `/tmp/home with % $ " quote \ slash`}
	sample := declaredUnitSample(t, "/tmp/albedo-home")
	sample = bytes.ReplaceAll(sample, []byte(`Environment="ALBEDO_HOME=/tmp/albedo-home"`), []byte(`Environment="ALBEDO_HOME=/tmp/home with %% $ \" quote \\ slash"`))
	sample = bytes.ReplaceAll(sample, []byte("append:/tmp/albedo-home/daemon.log"), []byte(`append:/tmp/home with %% $ " quote \ slash/daemon.log`))
	definition, err := unit.parseDeclaration(sample)
	if err != nil || definition.Environment["ALBEDO_HOME"] != unit.home {
		t.Fatalf("literal home was split or expanded: %+v %v", definition, err)
	}
}

func TestDeclarativeRegistrationOnlyAppliesToDefaultHome(t *testing.T) {
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		t.Skip("native user services require Linux or macOS")
	}
	userHome := t.TempDir()
	t.Setenv("HOME", userHome)
	owned, err := ForDaemon(filepath.Join(userHome, ".albedo"))
	if err != nil {
		t.Fatal(err)
	}
	declared, ok := owned.companion()
	want := "albedo.service"
	if runtime.GOOS == "darwin" {
		want = "systems.albedo.daemon"
	}
	if !ok || declared.Name() != want || !declared.declarative {
		t.Fatalf("default registration: %+v", declared)
	}
	reverse, ok := declared.companion()
	if !ok || reverse.Name() != owned.Name() || reverse.Path() != owned.Path() {
		t.Fatal("companion did not preserve CLI registration")
	}
	custom, err := ForDaemon(filepath.Join(userHome, "another-home"))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok = custom.companion(); ok {
		t.Fatal("default declaration claimed a custom home")
	}
}
