package forms

import (
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"

	"albedo/cli/internal/terminalclient/chrome"

	"github.com/charmbracelet/x/ansi"
)

// SessionChoice is a form's session picker: the sessions it offers in order,
// the one the screen was opened from, and the one chosen, which starts there.
// The form's field text filters the offer.
type SessionChoice struct {
	Current, Chosen string
	Sessions        []daemon.Session
}

// matches are the sessions query leaves, in order.
func (c *SessionChoice) matches(query string) []daemon.Session {
	query = strings.ToLower(strings.TrimSpace(query))
	var out []daemon.Session
	for _, s := range c.Sessions {
		if query == "" || strings.Contains(strings.ToLower(chrome.SessionTitle(s.Title)+" "+chrome.HomePath(s.Workspace)+" "+s.ID), query) {
			out = append(out, s)
		}
	}
	return out
}

func (c *SessionChoice) chosenIndex(matches []daemon.Session) int {
	return slices.IndexFunc(matches, func(s daemon.Session) bool { return s.ID == c.Chosen })
}

// Step chooses the next (up: previous) match, wrapping around; it reports
// whether the key was for the picker.
func (c *SessionChoice) Step(query, key string) bool {
	if key != "up" && key != "down" {
		return false
	}
	matches := c.matches(query)
	if len(matches) == 0 {
		return true
	}
	i := c.chosenIndex(matches)
	if i < 0 {
		i = 0
	} else {
		by := 1
		if key == "up" {
			by = -1
		}
		i = (i + by + len(matches)) % len(matches)
	}
	c.Chosen = matches[i].ID
	return true
}

// Follow keeps the choice among the matches after the query changed.
func (c *SessionChoice) Follow(query string) {
	matches := c.matches(query)
	if len(matches) == 0 {
		c.Chosen = ""
	} else if c.chosenIndex(matches) < 0 {
		c.Chosen = matches[0].ID
	}
}

// Label names the chosen session.
func (c *SessionChoice) Label() string {
	if c.Chosen == "" {
		return "no session selected"
	}
	return SessionLabel(c.Sessions, c.Chosen, c.Current)
}

// Rows lists the matching sessions around the chosen one.
func (c *SessionChoice) Rows(query, indent string, width int) []string {
	matches := c.matches(query)
	if len(matches) == 0 {
		return []string{indent + chrome.DefaultStyles.Faint.Render("No sessions match. Try another search.")}
	}
	chosen := max(0, c.chosenIndex(matches))
	start := max(0, min(chosen-sessionChoices/2, len(matches)-sessionChoices))
	end := min(len(matches), start+sessionChoices)
	var rows []string
	w := width - len(indent)
	for i := start; i < end; i++ {
		label := SessionLabel(c.Sessions, matches[i].ID, c.Current)
		if i == chosen {
			rows = append(rows, indent+chrome.SelectedLine(ansi.Truncate(chrome.SelectBar()+" "+label, w, "…"), w))
		} else {
			rows = append(rows, indent+chrome.DefaultStyles.Faint.Render(ansi.Truncate("  "+label, w, "…")))
		}
	}
	var hidden []string
	if start > 0 {
		hidden = append(hidden, fmt.Sprintf("%d above", start))
	}
	if end < len(matches) {
		hidden = append(hidden, fmt.Sprintf("%d below", len(matches)-end))
	}
	if len(hidden) > 0 {
		rows = append(rows, indent+chrome.DefaultStyles.Faint.Render("  "+strings.Join(append(hidden, "type to filter"), " · ")))
	}
	return rows
}

// sessionChoices is how many matching sessions a picker shows at once.
const sessionChoices = 5

// SessionLabel names a session plainly enough to tell it apart from the
// others. Whether it is the session this screen was opened from comes first,
// and the title is capped, so a long title never hides the rest.
func SessionLabel(sessions []daemon.Session, id, current string) string {
	parts := []string{"session " + id[:min(8, len(id))]}
	if i := slices.IndexFunc(sessions, func(s daemon.Session) bool { return s.ID == id }); i >= 0 {
		s := sessions[i]
		parts = []string{ansi.Truncate(chrome.SessionTitle(s.Title), 32, "…")}
		if s.Workspace != "" {
			parts = append(parts, chrome.HomePath(s.Workspace))
		}
	}
	if id == current {
		parts = append([]string{"this session"}, parts...)
	}
	return strings.Join(parts, " · ")
}
