package storage

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"albedo/cli/internal/daemon"
)

func (s *Service) command(ctx context.Context, args ...string) (*exec.Cmd, error) {
	if s.Command == nil {
		return nil, errors.New("offline storage requires a local daemon executable; set ALBEDO_DAEMON or ALBEDO_ROOT, or query a running daemon without --offline")
	}
	return s.Command(ctx, args...)
}

func (s *Service) sqliteStorage(ctx context.Context, path string, owned bool) (daemon.StorageDatabase, error) {
	db := daemon.StorageDatabase{Sessions: []daemon.StorageSession{}}
	if err := ctx.Err(); err != nil {
		return db, err
	}
	scratch, err := os.MkdirTemp("", "albedo-storage-")
	if err != nil {
		return db, fmt.Errorf("create private offline storage snapshot: %w", err)
	}
	defer func() { _ = os.RemoveAll(scratch) }()
	mode := "inspect"
	if owned {
		mode = "inspect-owned"
	}
	command, err := s.command(ctx, "storage", mode, path, scratch)
	if err != nil {
		return db, err
	}
	var stderr bytes.Buffer
	command.Stderr = &stderr
	out, err := command.Output()
	if ctx.Err() != nil {
		return db, ctx.Err()
	}
	if err != nil {
		return db, fmt.Errorf("read disk usage from the database: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	if err := json.Unmarshal(out, &db); err != nil {
		return db, fmt.Errorf("decode the database disk usage report: %w", err)
	}
	return db, nil
}

func regularSize(path string) (int64, error) {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	if !info.Mode().IsRegular() {
		return 0, fmt.Errorf("expected a file, but found a different kind of entry: %s", path)
	}
	return info.Size(), nil
}

func storageFiles(ctx context.Context, dir string, eligible func(string, os.FileInfo) bool) (int64, []daemon.StorageFile, error) {
	stat, err := os.Lstat(dir)
	if errors.Is(err, os.ErrNotExist) {
		return 0, []daemon.StorageFile{}, nil
	}
	if err != nil {
		return 0, nil, err
	}
	if !stat.IsDir() {
		return 0, nil, fmt.Errorf("expected a directory for storage: %s", dir)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0, nil, err
	}
	var total int64
	candidates := []daemon.StorageFile{}
	for _, entry := range entries {
		if err := ctx.Err(); err != nil {
			return 0, nil, err
		}
		info, err := entry.Info()
		if err != nil {
			return 0, nil, err
		}
		if !info.Mode().IsRegular() {
			continue
		}
		total += info.Size()
		if eligible(entry.Name(), info) {
			candidates = append(candidates, daemon.StorageFile{Path: filepath.Join(dir, entry.Name()), Bytes: info.Size()})
		}
	}
	return total, candidates, nil
}

type fileIdentity struct {
	device deviceID
	inode  uint64
}

func shellSessionOutput(ctx context.Context, sessionDir string, seen map[fileIdentity]bool) (int64, error) {
	captures, err := os.ReadDir(sessionDir)
	if err != nil {
		return 0, err
	}
	var total int64
	for _, capture := range captures {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		info, err := capture.Info()
		if err != nil {
			return 0, err
		}
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !info.Mode().IsRegular() || !ok {
			continue
		}
		key := fileIdentity{device: stat.Dev, inode: stat.Ino}
		if !seen[key] {
			seen[key] = true
			total += info.Size()
		}
	}
	return total, nil
}

// shellOutput totals the shell captures under dir, <session>/<command> files.
// A fork's capture is a second name for its source's file, so each file
// counts once.
func shellOutput(ctx context.Context, dir string) (int64, error) {
	sessions, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	seen := map[fileIdentity]bool{}
	var total int64
	for _, session := range sessions {
		if !session.IsDir() {
			continue
		}
		sessionBytes, err := shellSessionOutput(ctx, filepath.Join(dir, session.Name()), seen)
		if err != nil {
			return 0, err
		}
		total += sessionBytes
	}
	return total, nil
}

func (s *Service) OfflineReport(ctx context.Context) (daemon.StorageReport, error) {
	return s.offlineReport(ctx, false)
}

func (s *Service) offlineReport(ctx context.Context, owned bool) (daemon.StorageReport, error) {
	home, now := s.Home, s.Now()
	if err := ctx.Err(); err != nil {
		return daemon.StorageReport{}, err
	}
	p := daemon.StorageReport{OldKernels: []daemon.StorageFile{}, OldBackups: []daemon.StorageFile{}, DB: daemon.StorageDatabase{Sessions: []daemon.StorageSession{}}}
	root, err := os.Lstat(home)
	if errors.Is(err, os.ErrNotExist) {
		return p, nil
	}
	if err != nil {
		return p, err
	}
	if !root.IsDir() {
		return p, fmt.Errorf("ALBEDO_HOME must be a directory: %s", home)
	}
	if err = s.inspectDatabase(ctx, filepath.Join(home, "albedo.sqlite"), owned, &p); err != nil {
		return p, err
	}
	known := make(map[string]bool, len(p.DB.Sessions))
	for _, session := range p.DB.Sessions {
		known[session.ID] = true
	}
	cutoff := now.Add(-30 * 24 * time.Hour)
	p.Kernels, p.OldKernels, err = storageFiles(ctx, filepath.Join(home, "kernels"), func(name string, info os.FileInfo) bool {
		return strings.HasSuffix(name, ".state") && !known[strings.TrimSuffix(name, ".state")] && info.ModTime().Before(cutoff)
	})
	if err != nil {
		return p, err
	}
	p.Backups, p.OldBackups, err = storageFiles(ctx, filepath.Join(home, "backups"), func(name string, info os.FileInfo) bool {
		if !migrationBackup(name) {
			return false
		}
		if info.ModTime().Before(cutoff) {
			return true
		}
		p.RecentBackups += info.Size()
		p.RecentBackupCount++
		return false
	})
	if err != nil {
		return p, err
	}
	if p.ShellOutput, err = shellOutput(ctx, filepath.Join(home, "shell-output")); err != nil {
		return p, err
	}
	if p.Other, err = otherHomeBytes(ctx, home); err != nil {
		return p, err
	}
	return p, nil
}

func (s *Service) inspectDatabase(ctx context.Context, dbPath string, owned bool, report *daemon.StorageReport) error {
	databaseInfo, err := os.Lstat(dbPath)
	databaseExists := err == nil
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if databaseExists {
		if !databaseInfo.Mode().IsRegular() {
			return fmt.Errorf("expected a file, but found a different kind of entry: %s", dbPath)
		}
		report.Database = databaseInfo.Size()
	}
	for _, suffix := range []string{"-wal", "-shm"} {
		size, sizeErr := regularSize(dbPath + suffix)
		if sizeErr != nil {
			return sizeErr
		}
		report.WAL += size
	}
	if databaseExists {
		db, err := s.sqliteStorage(ctx, dbPath, owned)
		if err != nil {
			return err
		}
		report.DB = db
	}
	return nil
}

func otherHomeBytes(ctx context.Context, home string) (int64, error) {
	entries, err := os.ReadDir(home)
	if err != nil {
		return 0, err
	}
	var total int64
	for _, entry := range entries {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		switch entry.Name() {
		case "kernels", "backups", "albedo.sqlite", "albedo.sqlite-wal", "albedo.sqlite-shm":
			continue
		}
		info, err := entry.Info()
		if err != nil {
			return 0, err
		}
		if info.Mode().IsRegular() {
			total += info.Size()
		}
	}
	return total, nil
}

// migrationBackup reports whether name is a finished copy the daemon took
// before breaking migrations or before the image-store upgrade. A `.partial`
// copy is startup's to remove.
func migrationBackup(name string) bool {
	return (strings.HasPrefix(name, "albedo-before-breaking-") || strings.HasPrefix(name, "albedo-before-image-store-")) && strings.HasSuffix(name, ".sqlite")
}
