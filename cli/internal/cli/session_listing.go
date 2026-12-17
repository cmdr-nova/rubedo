package cli

import (
	"fmt"
	"strings"
	"text/tabwriter"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui/presentation"
)

func sessionListing(sessions []daemon.Session, now time.Time) string {
	var listing strings.Builder
	writer := tabwriter.NewWriter(&listing, 0, 4, 2, ' ', 0)
	visible := false
	for _, session := range sessions {
		if session.Archived {
			continue
		}
		if !visible {
			_, _ = fmt.Fprintln(writer, "ID\tTITLE\tWORKSPACE\tLAST ASSISTANT")
			visible = true
		}
		title := presentation.SessionText(session.Title)
		title = strings.TrimSpace(title)
		if title == "" {
			title = "session name unavailable"
		}
		prefixLength := min(8, len(session.ID))
		for _, other := range sessions {
			if other.ID == session.ID {
				continue
			}
			for prefixLength < len(session.ID) && strings.HasPrefix(other.ID, session.ID[:prefixLength]) {
				prefixLength++
			}
		}
		shortID := session.ID[:prefixLength]
		workspace := presentation.SessionText(strings.TrimSpace(session.Workspace))
		if workspace == "" {
			workspace = "—"
		}
		_, _ = fmt.Fprintf(writer, "%s\t%s\t%s\t%s\n", shortID, title, workspace, presentation.AssistantAge(session.LastAssistantAt, now))
	}
	if !visible {
		return "no sessions"
	}
	_ = writer.Flush()
	return strings.TrimRight(listing.String(), "\n")
}
