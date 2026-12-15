package chrome

import (
	"strings"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

// Confirm is the one way a screen asks before something far-reaching:
// enter does it, esc leaves it, and every other key is ignored, so a stray
// press while you read the question changes nothing.
type Confirm struct {
	Prompt string // what will happen, and the question
	verb   string // what enter does, in the hint
	What   string // which action this asks about; the screen dispatches on it
	Target string // what the action applies to
	Failed bool   // the last attempt failed, so enter retries
}

func (c *Confirm) Asking() bool { return c.Prompt != "" }

func (c *Confirm) Ask(what, target, verb, prompt string) {
	*c = Confirm{Prompt: prompt, verb: verb, What: what, Target: target}
}

func (c *Confirm) Dismiss() { *c = Confirm{} }

// Key settles a key press while asking: yes on enter, dismissed on esc,
// and ignored otherwise. It reports whether the key was for the question.
func (c *Confirm) Key(msg tea.KeyPressMsg) (yes bool) {
	switch msg.String() {
	case "enter":
		return true
	case "esc", "ctrl+c":
		c.Dismiss()
	}
	return false
}

// Footer is the question, the last failure if there was one, and the keys.
func (c *Confirm) Footer(width int, failure string) string {
	return c.RenderFooter(FooterLine, width, failure)
}

func (c *Confirm) RenderFooter(render FooterRenderer, width int, failure string) string {
	var rows []string
	for line := range strings.SplitSeq(ansi.Wrap(PlainText(c.Prompt), max(1, width-1), " "), "\n") {
		rows = append(rows, " "+DefaultStyles.Warning.Render(line))
	}
	if failure != "" {
		rows = append(rows, " "+DefaultStyles.Error.Render(ansi.Truncate(SingleLine(failure), max(1, width-1), "…")))
	}
	return strings.Join(append(rows, render(width, c.Hints(failure), "", false)), "\n")
}

func (c *Confirm) Hints(failure string) []Hint {
	verb := SingleLine(c.verb)
	if c.Failed || failure != "" {
		verb = "retry"
	}
	return []Hint{{Key: "enter", Does: verb}, {Key: "esc", Does: "cancel"}}
}
