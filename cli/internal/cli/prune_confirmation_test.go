package cli

import (
	"bytes"
	"context"
	"io"
	"maps"
	"slices"
	"strings"
	"testing"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/storage"
	"albedo/cli/internal/terminal"
	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
)

// Deleting a session reaches the daemon only after approval: --yes, or a yes
// typed at a terminal. Without a terminal and without --yes the command fails
// and deletes nothing.
func TestSessionPruneDeletesOnlyAfterApproval(t *testing.T) {
	const id = "019c1234-5678-7000-8000-000000000001"
	answers := map[string]bool{"y\n": true, "YES\n": true, "n\n": false, "\n": false, "": false, "maybe\n": false}
	typed := slices.Sorted(maps.Keys(answers))
	home := t.TempDir()
	property.Check(t, func(r *rapid.T) {
		yes := rapid.Bool().Draw(r, "yes")
		capable := rapid.Bool().Draw(r, "terminal")
		answer := rapid.SampledFrom(typed).Draw(r, "answer")
		var deleted [][]string
		store := &storage.Service{
			Home: home, Now: time.Now,
			OnlineReport: func(context.Context) (*daemon.StorageReport, error) {
				return &daemon.StorageReport{DB: daemon.StorageDatabase{Sessions: []daemon.StorageSession{{ID: id}}}}, nil
			},
			DeleteSessions: func(_ context.Context, ids []string) error {
				deleted = append(deleted, ids)
				return nil
			},
		}
		args := []string{"storage", "prune", "--session", id}
		if yes {
			args = append(args, "--yes")
		}
		err := Execute(context.Background(), args, Dependencies{Storage: store, Terminal: &terminal.Service{Capable: capable}}, Streams{In: strings.NewReader(answer), Out: &bytes.Buffer{}, Err: io.Discard})
		approved := yes || (capable && answers[answer])
		if approved != (len(deleted) == 1) || len(deleted) > 1 {
			r.Fatalf("approved=%v deleted=%v err=%v", approved, deleted, err)
		}
		if approved && deleted[0][0] != id {
			r.Fatalf("deleted %v, want %s", deleted, id)
		}
		if (err != nil) != (!yes && !capable) {
			r.Fatalf("unexpected result for yes=%v terminal=%v: %v", yes, capable, err)
		}
	})
}
