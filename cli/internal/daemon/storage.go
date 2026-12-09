package daemon

import (
	"context"
	"io"
	"net/http"

	"albedo/cli/internal/daemon/protocol"
)

type StorageFile struct {
	Path  string `json:"path"`
	Bytes int64  `json:"bytes"`
}

type StorageSession struct {
	ID    string `json:"id"`
	Bytes int64  `json:"bytes"`
}

type StorageDatabase struct {
	Sessions  []StorageSession `json:"sessions"`
	Images    int64            `json:"images"`
	FreePages int64            `json:"free_pages"`
	PageSize  int64            `json:"page_size"`
}

type StorageReport struct {
	OldKernels        []StorageFile   `json:"old_kernels"`
	OldBackups        []StorageFile   `json:"old_backups"`
	DB                StorageDatabase `json:"db"`
	Database          int64           `json:"database"`
	WAL               int64           `json:"wal"`
	Kernels           int64           `json:"kernels"`
	Backups           int64           `json:"backups"`
	Other             int64           `json:"other"`
	ShellOutput       int64           `json:"shell_output"`
	RecentBackups     int64           `json:"recent_backups"`
	RecentBackupCount int             `json:"recent_backup_count"`
}

func GetStorageReport(ctx context.Context, conn *Connection) (StorageReport, error) {
	result := StorageReport{OldKernels: []StorageFile{}, OldBackups: []StorageFile{}, DB: StorageDatabase{Sessions: []StorageSession{}}}
	params := protocol.GetStorageParams{Limit: new(int64(200))}
	seenSessions, seenFiles := map[string]bool{}, map[string]bool{}
	seenTokens := map[[2]string]bool{}
	for {
		page, err := fetchStorageReportPage(ctx, conn, &params)
		if err != nil {
			return result, err
		}
		mergeStorageReportPage(&result, page, seenSessions, seenFiles)
		hasMore, err := advanceStorageCursor(&params, page, seenTokens)
		if err != nil {
			return result, err
		}
		if !hasMore {
			return result, nil
		}
	}
}

func fetchStorageReportPage(ctx context.Context, conn *Connection, params *protocol.GetStorageParams) (protocol.StorageReport, error) {
	var page protocol.StorageReport
	err := executeRead(ctx, conn, operation{Capability: "storage_report", Name: "read storage", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetStorageRequest(base, params)
	}, Policy: readRecovery}, func(data []byte) error {
		return decodeRequired(data, &page)
	})
	return page, err
}

func mergeStorageReportPage(result *StorageReport, page protocol.StorageReport, seenSessions, seenFiles map[string]bool) {
	result.Database = page.Database.MainFileBytes
	result.WAL = page.Database.WalBytes
	result.DB.Images = page.Images.Bytes
	result.DB.FreePages = page.Database.FreePageCount
	result.DB.PageSize = page.Database.PageSizeBytes
	result.Kernels = page.Files.Totals.KernelBytes
	result.Backups = page.Files.Totals.BackupBytes
	result.Other = page.Files.Totals.OtherBytes
	result.ShellOutput = page.Files.Totals.ShellOutputBytes
	result.RecentBackups = page.Files.Totals.RecentBackupBytes
	result.RecentBackupCount = int(page.Files.Totals.RecentBackupCount)
	for _, row := range page.Sessions.Items {
		if seenSessions[row.ID] {
			continue
		}
		seenSessions[row.ID] = true
		result.DB.Sessions = append(result.DB.Sessions, StorageSession{ID: row.ID, Bytes: row.EstimatedContentBytes})
	}
	mergeStorageFiles(result, page.Files, seenFiles)
}

func mergeStorageFiles(result *StorageReport, page protocol.StorageFilePage, seenFiles map[string]bool) {
	for _, row := range page.Items {
		if seenFiles[row.Path] {
			continue
		}
		seenFiles[row.Path] = true
		if !row.CleanupCandidate {
			continue
		}
		file := StorageFile{Path: row.Path, Bytes: row.Bytes}
		switch row.Category {
		case "kernel":
			result.OldKernels = append(result.OldKernels, file)
		case "backup":
			result.OldBackups = append(result.OldBackups, file)
		}
	}
}

func advanceStorageCursor(params *protocol.GetStorageParams, page protocol.StorageReport, seenTokens map[[2]string]bool) (bool, error) {
	if page.Sessions.Next == nil && page.Files.Next == nil {
		return false, nil
	}
	if page.Sessions.Next != nil {
		params.SessionsNext = page.Sessions.Next
	}
	if page.Files.Next != nil {
		params.FilesNext = page.Files.Next
	}
	key := [2]string{value(params.SessionsNext), value(params.FilesNext)}
	if seenTokens[key] {
		return false, fieldError("storage page cursor")
	}
	seenTokens[key] = true
	return true, nil
}
