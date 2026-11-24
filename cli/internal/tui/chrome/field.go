package chrome

import (
	"charm.land/bubbles/v2/textinput"
)

// NewField is a text input that follows a label instead of a prompt.
func NewField() textinput.Model {
	input := NewTextInput()
	input.Prompt = ""
	return input
}
