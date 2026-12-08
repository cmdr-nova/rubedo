package tui

import (
	"slices"
	"strings"

	"albedo/cli/internal/tui/chrome"

	"github.com/charmbracelet/x/ansi"
)

// Effort choices come from the active model, not the command catalog's examples.
func (m *ChatModel) openEffortSelector(levels []string) {
	m.effortLevels = slices.Clone(levels)
	m.effortDefaultChoice = "inherit"
	if m.Effort == "default" {
		m.effortDefaultChoice = "default"
	}
	m.rebuildEffortOptions(reasoningEffort(m.Effort, m.effortDefault, m.effortProfile))
	m.TextArea.Reset()
	m.syncLayout()
}

func levelChoices(levels []string, defaultLevel string) []string {
	choices := slices.Clone(levels)
	if defaultLevel == "" {
		return append([]string{"inherit"}, choices...)
	}
	if !slices.Contains(choices, defaultLevel) {
		choices = append(choices, defaultLevel)
	}
	return choices
}

func (m *ChatModel) rebuildEffortOptions(selected string) {
	preferred := reasoningEffort(m.effortDefaultChoice, m.effortDefault, m.effortProfile)
	m.effortOptions = levelChoices(m.effortLevels, preferred)
	if selected == "" {
		selected = preferred
	}
	if selected == "" {
		selected = "inherit"
	}
	m.effortSelected = max(0, slices.Index(m.effortOptions, selected))
}

func (m *ChatModel) effortVisibleRows() int {
	return min(len(m.effortOptions), max(1, m.Height-10))
}

func (m *ChatModel) effortWindowStart() int {
	visible := m.effortVisibleRows()
	return max(0, min(m.effortSelected-visible/2, len(m.effortOptions)-visible))
}

func (m *ChatModel) effortSelectorView() string {
	width := m.chatWidth()
	visible := m.effortVisibleRows()
	start := m.effortWindowStart()
	rows := make([]string, 0, visible)
	for i := start; i < start+visible; i++ {
		choice := m.effortOptions[i]
		label := reasoningName(choice)
		preferred := reasoningEffort(m.effortDefaultChoice, m.effortDefault, m.effortProfile)
		switch {
		case choice == "inherit":
			label = "Provider default · level not reported"
		case !slices.Contains(m.effortLevels, choice) && (choice != preferred || !m.usesAdapterEffortDefault()):
			label += " · Unsupported"
		case choice == preferred:
			label += " · Default"
		}
		marker, style := "  ", chrome.DefaultStyles.Muted
		if i == m.effortSelected {
			marker, style = "● ", chrome.DefaultStyles.Selected.Bold(true)
		}
		rows = append(rows, style.Render(ansi.Truncate(marker+label, width, "…")))
	}
	return strings.Join(rows, "\n")
}

func (m *ChatModel) selectedEffort() string {
	if len(m.effortOptions) == 0 {
		return m.Effort
	}
	choice := m.effortOptions[m.effortSelected]
	if choice == "inherit" || choice == reasoningEffort(m.effortDefaultChoice, m.effortDefault, m.effortProfile) {
		return m.effortDefaultChoice
	}
	return choice
}

func (m *ChatModel) effortSelectorDescription() string {
	effective := reasoningEffort(m.selectedEffort(), m.effortDefault, m.effortProfile)
	if effective != "" && !slices.Contains(m.effortLevels, effective) && !m.usesAdapterEffortDefault() {
		return "Unsupported by this model; choose another level or use ctrl+t for the model default"
	}
	return reasoningSource(m.selectedEffort(), m.effortDefault, m.effortProfile, m.Provider, m.effortDefaultSource)
}

func (m *ChatModel) effortSelectorHint() string {
	hint := "↑↓ choose · enter · esc"
	if m.selectedEffort() != "inherit" {
		hint += " · ctrl+x reset"
	}
	if profileEffort(m.effortProfile) {
		action := "model default"
		if m.effortDefaultChoice == "default" {
			action = "profile default"
		}
		hint += " · ctrl+t " + action
	}
	return hint
}

func (m *ChatModel) usesAdapterEffortDefault() bool {
	choice := m.selectedEffort()
	return m.effortDefaultSource == "albedo" && (choice == "default" || choice == "inherit" && !profileEffort(m.effortProfile))
}
