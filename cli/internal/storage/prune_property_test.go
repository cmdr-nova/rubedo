package storage

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/property"

	"pgregory.net/rapid"
)

// A generated home's file, as the model sees it.
type pruneFile struct {
	dir, name string
	old       bool
	symlink   bool
}

// Prune deletes only what the preview lists: an unused Python state file or
// a finished migration backup older than 30 days. A live session's state, a
// recent backup, a partial copy, an unrelated file and a symlink are never
// listed. The expected lists are worked from those rules for each generated
// home. The homes have no database, so the report reads files alone: a live
// session's state staying, deleting exactly an approved list, and refusing
// one that changed are TestStoragePreviewAndOfflinePrune's and
// TestCleanupRevalidatesBeforeAnyDeletion's, which boot the helper that
// reads SQLite and deletes, too slow to run per case.
func TestPruneListsExactlyTheEligibleFiles(t *testing.T) {
	t.Parallel()
	now := time.Now()
	property.Check(t, func(r *rapid.T) {
		home := t.TempDir()
		kernelNames := []string{"gone.state", "other.state", "notes.txt", "x.state.originals"}
		backupNames := []string{
			"albedo-before-breaking-1.sqlite", "albedo-before-breaking-2.sqlite",
			"albedo-before-image-store-1.sqlite", "albedo-before-breaking-3.sqlite.partial",
			"personal.sqlite",
		}
		var files []pruneFile
		for _, dir := range []string{"kernels", "backups"} {
			names := kernelNames
			if dir == "backups" {
				names = backupNames
			}
			if err := os.Mkdir(filepath.Join(home, dir), 0o700); err != nil {
				r.Fatal(err)
			}
			for _, name := range names {
				if !rapid.Bool().Draw(r, "present "+name) {
					continue
				}
				files = append(files, pruneFile{
					dir: dir, name: name,
					old:     rapid.Bool().Draw(r, "old "+name),
					symlink: rapid.IntRange(0, 5).Draw(r, "symlink "+name) == 0,
				})
			}
		}
		// Ages a minute either side of the cutoff, so rounding cannot decide.
		cutoff := now.Add(-30 * 24 * time.Hour)
		for _, file := range files {
			path := filepath.Join(home, file.dir, file.name)
			if file.symlink {
				target := filepath.Join(home, "target-"+file.name)
				if err := os.WriteFile(target, []byte("data"), 0o600); err != nil {
					r.Fatal(err)
				}
				if err := os.Symlink(target, path); err != nil {
					r.Fatal(err)
				}
				continue
			}
			if err := os.WriteFile(path, []byte("data"), 0o600); err != nil {
				r.Fatal(err)
			}
			at := cutoff.Add(time.Minute)
			if file.old {
				at = cutoff.Add(-time.Minute)
			}
			if err := os.Chtimes(path, at, at); err != nil {
				r.Fatal(err)
			}
		}
		var oldKernels, oldBackups []string
		recent := 0
		for _, file := range files {
			path := filepath.Join(home, file.dir, file.name)
			if file.symlink {
				continue
			}
			switch {
			case file.dir == "kernels" && filepath.Ext(file.name) == ".state":
				if file.old {
					oldKernels = append(oldKernels, path)
				}
			case file.dir == "backups" && (bytes.HasPrefix([]byte(file.name), []byte("albedo-before-breaking-")) || bytes.HasPrefix([]byte(file.name), []byte("albedo-before-image-store-"))) && filepath.Ext(file.name) == ".sqlite":
				if file.old {
					oldBackups = append(oldBackups, path)
				} else {
					recent++
				}
			}
		}
		service := testService(home)
		service.Now = func() time.Time { return now }
		report, err := service.OfflineReport(t.Context())
		if err != nil {
			r.Fatal(err)
		}
		if got := paths(report.OldKernels); !sameSet(got, oldKernels) {
			r.Fatalf("old kernels %v, want %v", got, oldKernels)
		}
		if got := paths(report.OldBackups); !sameSet(got, oldBackups) {
			r.Fatalf("old backups %v, want %v", got, oldBackups)
		}
		if report.RecentBackupCount != recent {
			r.Fatalf("recent backups %d, want %d", report.RecentBackupCount, recent)
		}
	})
}

func paths(files []daemon.StorageFile) []string {
	var out []string
	for _, file := range files {
		out = append(out, file.Path)
	}
	return out
}

func sameSet(a, b []string) bool {
	a, b = slices.Clone(a), slices.Clone(b)
	slices.Sort(a)
	slices.Sort(b)
	return fmt.Sprint(a) == fmt.Sprint(b)
}
