package widgets

import (
	"albedo/cli/internal/terminalclient/chrome"

	"charm.land/bubbles/v2/textinput"
)

// NewFilter is a focused search field.
func NewFilter(placeholder string) textinput.Model {
	input := chrome.NewField()
	input.Placeholder = placeholder
	st := input.Styles()
	st.Focused.Placeholder, st.Blurred.Placeholder = chrome.DefaultStyles.Faint, chrome.DefaultStyles.Faint
	input.SetStyles(st)
	input.Focus()
	return input
}
