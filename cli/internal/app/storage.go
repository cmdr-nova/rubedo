package app

import (
	"context"

	"albedo/cli/internal/daemon"
)

// StorageReport attaches to a running daemon without launching or upgrading it.
// A nil report means discovery found no running daemon.
func (s *Service) StorageReport(ctx context.Context) (*daemon.StorageReport, error) {
	conn, err := s.Existing(ctx)
	if err != nil || conn == nil {
		return nil, err
	}
	defer conn.HTTPClient().CloseIdleConnections()
	report, err := daemon.GetStorageReport(ctx, conn)
	if err != nil {
		return nil, err
	}
	return &report, nil
}

// HistoryCompression reads whether a running daemon's old transcripts are
// compressed. A nil answer means that no daemon runs, or that this one never
// asks.
func (s *Service) HistoryCompression(ctx context.Context) (*daemon.HistoryCompression, error) {
	return s.historyCompression(ctx, daemon.GetHistoryCompression)
}

// ChooseHistoryCompression compresses a running daemon's old transcripts, or
// keeps them as they are. A nil answer is as for HistoryCompression.
func (s *Service) ChooseHistoryCompression(ctx context.Context, compress bool) (*daemon.HistoryCompression, error) {
	return s.historyCompression(ctx, func(ctx context.Context, conn *daemon.Connection) (daemon.HistoryCompression, error) {
		return daemon.ChooseHistoryCompression(ctx, conn, compress)
	})
}

func (s *Service) historyCompression(ctx context.Context, ask func(context.Context, *daemon.Connection) (daemon.HistoryCompression, error)) (*daemon.HistoryCompression, error) {
	conn, err := s.Existing(ctx)
	if err != nil || conn == nil {
		return nil, err
	}
	defer conn.HTTPClient().CloseIdleConnections()
	if !daemon.HistoryCompressionSupported(conn) {
		return nil, nil //nolint:nilnil // documented: nothing to compress there
	}
	state, err := ask(ctx, conn)
	if err != nil {
		return nil, err
	}
	return &state, nil
}
