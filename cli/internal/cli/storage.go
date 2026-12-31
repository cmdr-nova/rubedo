package cli

import (
	"cmp"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"slices"
	"strings"
	"syscall"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/storage"
	"albedo/cli/internal/terminalclient/chrome"

	"github.com/spf13/cobra"
)

func newStorage(deps Dependencies) *cobra.Command {
	var asJSON, sessions, offline bool
	command := &cobra.Command{Use: "storage", Short: "show disk usage or clean up selected data", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		var preview *daemon.StorageReport
		var err error
		if !offline {
			preview, err = deps.Application.StorageReport(cmd.Context())
			if err != nil {
				return err
			}
		}
		if preview == nil {
			report, reportErr := deps.Storage.OfflineReport(cmd.Context())
			if reportErr != nil {
				return reportErr
			}
			preview = &report
		}
		if asJSON {
			return writeJSON(cmd.OutOrStdout(), preview, true)
		}
		if err := storagePrint(cmd.OutOrStdout(), *preview, sessions); err != nil {
			return err
		}
		if !offline {
			if err := printCompression(cmd, deps); err != nil {
				return err
			}
		}
		return storageHint(cmd.OutOrStdout())
	}}
	command.Flags().BoolVar(&offline, "offline", false, "inspect local storage without contacting the daemon")
	command.Flags().BoolVar(&asJSON, "json", false, "print the full storage report as JSON")
	command.Flags().BoolVar(&sessions, "sessions", false, "show estimated sizes by session")
	command.MarkFlagsMutuallyExclusive("json", "sessions")
	command.AddCommand(newPrune(deps), newCompress(deps))
	return command
}

// printCompression says whether old transcripts are compressed, where the
// daemon has any.
func printCompression(cmd *cobra.Command, deps Dependencies) error {
	state, err := deps.Application.HistoryCompression(cmd.Context())
	if err != nil || state == nil || state.Status == daemon.HistoryNone {
		return err
	}
	_, err = fmt.Fprintln(cmd.OutOrStdout(), "Old transcripts: "+compressionLine(*state))
	return err
}

func newCompress(deps Dependencies) *cobra.Command {
	var keep bool
	command := &cobra.Command{Use: "compress", Short: "compress the transcripts saved before albedo compressed them", Long: `Compress the transcripts saved before albedo compressed new ones.

This runs in the background of a running daemon while you keep working, and
carries on after a restart. albedo storage shows how far it is. Old transcripts
that are not compressed stay readable, so --keep leaves them alone or stops a
run that is going on.

The database file keeps its size. To shrink it as well, stop the daemon and run
albedo storage prune --vacuum.`, Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		state, err := deps.Application.ChooseHistoryCompression(cmd.Context(), !keep)
		if err != nil {
			return err
		}
		if state == nil {
			return errors.New("no running albedo can compress old transcripts; start albedo and try again")
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "Old transcripts: "+compressionLine(*state))
		return err
	}}
	command.Flags().BoolVar(&keep, "keep", false, "leave old transcripts as they are, or stop compressing them")
	return command
}

// compressionLine says what became of old transcripts, and what to run next.
func compressionLine(state daemon.HistoryCompression) string {
	size := chrome.ByteSize(state.OldBytes)
	switch state.Status {
	case daemon.HistoryUndecided, daemon.HistoryKept:
		return size + " not compressed (compress them with albedo storage compress)"
	case daemon.HistoryRunning:
		return fmt.Sprintf("compressing %s in the background, %d%% done", size, state.Percent)
	case daemon.HistoryFailed:
		reason := ""
		if state.Failure != nil {
			reason = ": " + chrome.SingleLine(state.Failure.Detail)
		}
		return fmt.Sprintf("compressing stopped at %d%%%s (try again with albedo storage compress)", state.Percent, reason)
	case daemon.HistoryFinished:
		return "compressed, " + chrome.ByteSize(state.SavedBytes) + " smaller"
	}
	return "nothing to compress"
}

func newPrune(deps Dependencies) *cobra.Command {
	var options storage.CleanupOptions
	var yes bool
	command := &cobra.Command{Use: "prune", Short: "preview and confirm storage cleanup", Long: `Preview storage cleanup and ask for confirmation. --yes approves the preview without a terminal.

--all removes unused Python state files and migration backups older than 30 days,
then shrinks the database. It keeps all sessions and recent backups.

Use --session with a running daemon and a full session ID. Delete child sessions
before their parent. Run --old-kernels, --backups, --vacuum, or --all in a
separate command with the daemon stopped. Vacuum may require
temporary disk space equal to the database size. Session sizes exclude shared images.`, Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		plan, err := deps.Storage.PlanCleanup(cmd.Context(), options)
		if err != nil {
			return err
		}
		if renderErr := renderCleanup(cmd, plan); renderErr != nil {
			return renderErr
		}
		if !yes {
			approved, confirmErr := deps.Terminal.ConfirmCleanup(len(options.Sessions) > 0)
			if confirmErr != nil {
				return confirmErr
			}
			if !approved {
				return nil
			}
		}
		ctx, stop := signal.NotifyContext(cmd.Context(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		result, err := deps.Storage.ApplyCleanup(ctx, plan)
		if err != nil {
			return err
		}
		if result.VacuumSkipped {
			_, err = fmt.Fprintln(cmd.OutOrStdout(), "The database has no unused space to reclaim. Skipping --vacuum.")
		}
		if result.Vacuumed {
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Database shrunk from %s to %s (%s reclaimed). Shared images are still stored once.\n", chrome.ByteSize(result.Before), chrome.ByteSize(result.After), chrome.ByteSize(max(0, result.Before-result.After)))
		}
		return err
	}}
	command.Flags().StringArrayVar(&options.Sessions, "session", nil, "full session ID to permanently delete (repeatable)")
	command.Flags().BoolVar(&options.All, "all", false, "clean eligible files and vacuum; keep sessions")
	command.Flags().BoolVar(&options.OldKernels, "old-kernels", false, "remove orphan .state files older than 30 days")
	command.Flags().BoolVar(&options.Backups, "backups", false, "remove migration SQLite backups older than 30 days")
	command.Flags().BoolVar(&options.Vacuum, "vacuum", false, "reclaim unused SQLite pages")
	command.Flags().BoolVar(&yes, "yes", false, "approve the preview without a terminal")
	return command
}

func renderCleanup(cmd *cobra.Command, plan storage.CleanupPlan) error {
	preview, options := plan.Preview(), plan.Options()
	if err := storagePrint(cmd.OutOrStdout(), preview, false); err != nil {
		return err
	}
	_, err := fmt.Fprint(cmd.OutOrStdout(), formatCleanupActions(preview, options))
	return err
}

func formatCleanupActions(preview daemon.StorageReport, options storage.CleanupOptions) string {
	var text strings.Builder
	if len(options.Sessions) > 0 {
		for _, id := range options.Sessions {
			fmt.Fprintf(&text, "Permanently delete session %s\n", id)
		}
		return text.String()
	}
	writeCleanupFiles(&text, preview, options)
	if options.Vacuum {
		fmt.Fprintf(&text, "Shrink the database to reclaim up to %s of unused disk space.\n", chrome.ByteSize(preview.DB.FreePages*preview.DB.PageSize))
	}
	return text.String()
}

func writeCleanupFiles(text *strings.Builder, preview daemon.StorageReport, options storage.CleanupOptions) {
	if options.All {
		fmt.Fprintf(text, "Remove %d unused Python state files and %d old backups. Keep %d recent migration backups and all sessions.\n", len(preview.OldKernels), len(preview.OldBackups), preview.RecentBackupCount)
		return
	}
	if options.OldKernels {
		for _, file := range preview.OldKernels {
			fmt.Fprintf(text, "Remove %s\n", file.Path)
		}
	}
	if options.Backups {
		for _, file := range preview.OldBackups {
			fmt.Fprintf(text, "Remove %s\n", file.Path)
		}
	}
}

func storagePrint(w io.Writer, p daemon.StorageReport, sessions bool) error {
	var text strings.Builder
	fmt.Fprintf(&text, "Database: %s (%s reclaimable with albedo storage prune --vacuum while the daemon is stopped)\n", chrome.ByteSize(p.Database), chrome.ByteSize(p.DB.FreePages*p.DB.PageSize))
	fmt.Fprintf(&text, "Shared images: %s (each image is stored once)\n", chrome.ByteSize(p.DB.Images))
	fmt.Fprintf(&text, "Backups: %s · %d recent migration backups (%s) are kept for 30 days, including with --all\n",
		chrome.ByteSize(p.Backups), p.RecentBackupCount, chrome.ByteSize(p.RecentBackups))
	fmt.Fprintf(&text, "Database working files: %s\nPython state: %s\nShell output: %s\nOther files: %s\nSessions: %d\n",
		chrome.ByteSize(p.WAL), chrome.ByteSize(p.Kernels), chrome.ByteSize(p.ShellOutput), chrome.ByteSize(p.Other), len(p.DB.Sessions))
	var kernels, backups int64
	for _, f := range p.OldKernels {
		kernels += f.Bytes
	}
	for _, f := range p.OldBackups {
		backups += f.Bytes
	}
	fmt.Fprintf(&text, "Available to clean up: %d unused Python state files (%s), %d old backups (%s)\n", len(p.OldKernels), chrome.ByteSize(kernels), len(p.OldBackups), chrome.ByteSize(backups))
	if sessions {
		slices.SortFunc(p.DB.Sessions, func(a, b daemon.StorageSession) int { return cmp.Compare(b.Bytes, a.Bytes) })
		for _, s := range p.DB.Sessions {
			fmt.Fprintf(&text, "  %s  %s\n", chrome.ByteSize(s.Bytes), s.ID)
		}
	}
	_, err := io.WriteString(w, text.String())
	return err
}

func storageHint(w io.Writer) error {
	var text strings.Builder
	fmt.Fprintln(&text, "For session sizes, run albedo storage --sessions. For JSON, run albedo storage --json.")
	fmt.Fprintln(&text, "To clean up, stop Albedo after its work has finished with albedo daemon --stop, then run albedo storage prune --all. This does not delete sessions.")
	_, err := io.WriteString(w, text.String())
	return err
}

func newWorktrees(deps Dependencies) *cobra.Command {
	root := &cobra.Command{Use: "worktrees", Short: "inspect managed checkouts and reclaim build caches"}
	usage := &cobra.Command{Use: "usage", Short: "show logical file sizes by checkout", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		sizes, err := deps.Storage.WorktreeUsage(cmd.Context())
		if err != nil {
			return err
		}
		var total int64
		for _, row := range sizes {
			total += row.Bytes
			if _, err = fmt.Fprintf(cmd.OutOrStdout(), "%12s  %q\n", chrome.ByteSize(row.Bytes), row.ID); err != nil {
				return err
			}
		}
		_, err = fmt.Fprintf(cmd.OutOrStdout(), "%12s  total\n", chrome.ByteSize(total))
		return err
	}}
	var preview bool
	gc := &cobra.Command{Use: "gc", Short: "clear verified build caches in closed agent worktrees with the daemon stopped", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		report, err := deps.Storage.WorktreeGC(cmd.Context(), preview)
		if err != nil {
			return err
		}
		_, err = fmt.Fprint(cmd.OutOrStdout(), report)
		return err
	}}
	gc.Flags().BoolVar(&preview, "dry-run", false, "show eligible bytes without removing files")
	root.AddCommand(usage, gc)
	return root
}
