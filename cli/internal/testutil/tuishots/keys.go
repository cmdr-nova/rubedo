package tuishots

import tea "charm.land/bubbletea/v2"

// Typed builds key messages for typing text into a screen.
func Typed(text string) []tea.Msg {
	var keys []tea.Msg
	for _, r := range text {
		keys = append(keys, tea.KeyPressMsg{Code: r, Text: string(r)})
	}
	return keys
}
