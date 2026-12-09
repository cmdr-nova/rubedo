// Package storage inspects local usage and applies approved, revalidated cleanup plans.
package storage

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"time"

	"albedo/cli/internal/daemon"
)

// Service keeps offline inspection separate from daemon-backed session deletion.
type Service struct {
	Command        func(context.Context, ...string) (*exec.Cmd, error)
	OnlineReport   func(context.Context) (*daemon.StorageReport, error)
	Now            func() time.Time
	Running        func() (bool, error)
	DeleteSessions func(context.Context, []string) error
	Home           string
}
type CleanupOptions struct {
	Sessions                         []string
	All, OldKernels, Backups, Vacuum bool
}

// CleanupPlan exposes a copy of the preview; execution uses its private approved values.
type CleanupPlan struct {
	files   map[string]os.FileInfo
	home    string
	options CleanupOptions
	preview daemon.StorageReport
}

func (p CleanupPlan) Preview() daemon.StorageReport {
	result := p.preview
	result.DB.Sessions = slices.Clone(result.DB.Sessions)
	result.OldKernels = slices.Clone(result.OldKernels)
	result.OldBackups = slices.Clone(result.OldBackups)
	return result
}

func (p CleanupPlan) Options() CleanupOptions {
	options := p.options
	options.Sessions = slices.Clone(options.Sessions)
	return options
}

type CleanupResult struct {
	VacuumSkipped bool  `json:"VacuumSkipped"`
	Vacuumed      bool  `json:"Vacuumed"`
	Before        int64 `json:"Before"`
	After         int64 `json:"After"`
}

var storageID = regexp.MustCompile(`^(?:[0-9a-f]{32}|[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$`)

func (s *Service) PlanCleanup(ctx context.Context, options CleanupOptions) (CleanupPlan, error) {
	var plan CleanupPlan
	options, err := normalizeCleanupOptions(options)
	if err != nil {
		return plan, err
	}
	preview, err := s.loadCleanupPreview(ctx, options)
	if err != nil {
		return plan, err
	}
	if err = s.validateCleanupPlan(options, preview); err != nil {
		return plan, err
	}
	plan = CleanupPlan{preview: preview, options: options, home: s.Home, files: make(map[string]os.FileInfo)}
	if len(options.Sessions) > 0 {
		return plan, nil
	}
	files, err := snapshotCleanupFiles(ctx, preview)
	if err != nil {
		return CleanupPlan{}, err
	}
	plan.files = files
	return plan, nil
}

func validateSessionIDs(sessions []string) error {
	for i, id := range sessions {
		if !storageID.MatchString(id) {
			return errors.New("--session needs a full session ID; find it with albedo sessions")
		}
		if slices.Contains(sessions[:i], id) {
			return fmt.Errorf("session %s was selected more than once", id)
		}
	}
	return nil
}

func normalizeCleanupOptions(options CleanupOptions) (CleanupOptions, error) {
	options.Sessions = slices.Clone(options.Sessions)
	if err := validateSessionIDs(options.Sessions); err != nil {
		return options, err
	}
	hasSessions := len(options.Sessions) > 0
	hasFileOptions := options.OldKernels || options.Backups || options.Vacuum
	if options.All {
		if hasSessions || hasFileOptions {
			return options, errors.New("--all cannot be combined with other cleanup options; use --all on its own or choose individual options")
		}
		options.OldKernels, options.Backups, options.Vacuum = true, true, true
		hasFileOptions = true
	}
	if !hasSessions && !hasFileOptions {
		return options, errors.New("choose what to clean up: --all, --session, --old-kernels, --backups or --vacuum")
	}
	if hasSessions && hasFileOptions {
		return options, errors.New("delete sessions and clean up local files in separate commands; session deletion needs Albedo running, file cleanup needs it stopped")
	}
	return options, nil
}

func (s *Service) loadCleanupPreview(ctx context.Context, options CleanupOptions) (daemon.StorageReport, error) {
	if len(options.Sessions) == 0 {
		return s.OfflineReport(ctx)
	}
	if s.OnlineReport == nil {
		return daemon.StorageReport{}, errors.New("session deletion needs a running daemon; start Albedo, then try again")
	}
	online, err := s.OnlineReport(ctx)
	if err != nil {
		return daemon.StorageReport{}, err
	}
	if online == nil {
		return daemon.StorageReport{}, errors.New("session deletion needs a running daemon; start Albedo, then try again")
	}
	return *online, nil
}

func (s *Service) validateCleanupPlan(options CleanupOptions, preview daemon.StorageReport) error {
	if len(options.Sessions) == 0 {
		if options.OldKernels && preview.Database == 0 {
			return errors.New("cannot identify unused Python state files without the SQLite database; no files have been removed")
		}
		running, err := s.Running()
		if err != nil {
			return err
		}
		if running {
			return errors.New("cleanup needs Albedo stopped; no files have been removed; when its work has finished, run albedo daemon --stop, then try again")
		}
		return nil
	}
	for _, id := range options.Sessions {
		if !slices.ContainsFunc(preview.DB.Sessions, func(session daemon.StorageSession) bool { return session.ID == id }) {
			return fmt.Errorf("no session has the ID %s; use the full ID from albedo sessions", id)
		}
	}
	return nil
}

func snapshotCleanupFiles(ctx context.Context, preview daemon.StorageReport) (map[string]os.FileInfo, error) {
	files := make(map[string]os.FileInfo)
	for _, file := range append(slices.Clone(preview.OldKernels), preview.OldBackups...) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		info, err := os.Lstat(file.Path)
		if err != nil {
			return nil, err
		}
		files[file.Path] = info
	}
	return files, nil
}

func cleanupCandidateFiles(options CleanupOptions, preview daemon.StorageReport) []daemon.StorageFile {
	var files []daemon.StorageFile
	if options.OldKernels {
		files = append(files, preview.OldKernels...)
	}
	if options.Backups {
		files = append(files, preview.OldBackups...)
	}
	return files
}

func verifyFreshPreview(options CleanupOptions, preview, fresh daemon.StorageReport) error {
	if options.OldKernels && fresh.Database == 0 {
		return errors.New("database disappeared after the preview; no Python state files have been removed; restore the database and retry cleanup")
	}
	if options.OldKernels && !slices.Equal(preview.OldKernels, fresh.OldKernels) {
		return errors.New("unused Python state files changed after the preview; no files have been removed; run cleanup again to review the new list")
	}
	if options.Backups && !slices.Equal(preview.OldBackups, fresh.OldBackups) {
		return errors.New("backups changed after the preview; no backups have been removed; run cleanup again to review the new list")
	}
	return nil
}

// verifyApprovedFiles rechecks all approved candidates before deleting any,
// including replacements of equal size.
func verifyApprovedFiles(ctx context.Context, files []daemon.StorageFile, approved map[string]os.FileInfo) error {
	for _, file := range files {
		if err := ctx.Err(); err != nil {
			return err
		}
		info, err := os.Lstat(file.Path)
		if err != nil {
			return err
		}
		expected := approved[file.Path]
		if !info.Mode().IsRegular() || !os.SameFile(expected, info) || info.Size() != expected.Size() || !info.ModTime().Equal(expected.ModTime()) {
			return fmt.Errorf("file changed after the preview; cleanup stopped: %s", file.Path)
		}
	}
	return nil
}

func (s *Service) ApplyCleanup(ctx context.Context, plan CleanupPlan) (CleanupResult, error) {
	var result CleanupResult
	if plan.home != s.Home || plan.files == nil {
		return result, errors.New("cleanup plan does not belong to this storage directory")
	}
	options, preview := plan.options, plan.preview
	if len(options.Sessions) > 0 {
		return result, s.DeleteSessions(ctx, options.Sessions)
	}
	running, err := s.Running()
	if err != nil {
		return result, err
	}
	if running {
		return result, errors.New("daemon started while you were confirming cleanup; no files have been removed; stop Albedo and try again")
	}
	files := cleanupCandidateFiles(options, preview)
	helper, err := s.startMaintenance(ctx, files)
	if err != nil {
		return result, err
	}
	defer helper.close()
	fresh, err := s.offlineReport(ctx, true)
	if err != nil {
		if ctx.Err() != nil {
			return result, ctx.Err()
		}
		return result, err
	}
	if err := verifyFreshPreview(options, preview, fresh); err != nil {
		return result, err
	}
	if err := verifyApprovedFiles(ctx, files, plan.files); err != nil {
		return result, err
	}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	return helper.apply(ctx, options.Vacuum, fresh)
}
