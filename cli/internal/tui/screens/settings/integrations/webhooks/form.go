package webhooks

import (
	"errors"
	"regexp"
	"strings"

	"albedo/cli/internal/tui/screens/settings/forms"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// webhookForm adds a hook or edits one on a single screen: the session it
// wakes, its name, signing secret, and the header and prefix its sender signs
// with. The session and name are fixed once the hook exists.
type webhookForm struct {
	forms.Form
	forms.SessionChoice

	// Editing is the hook being edited; nil for a new hook.
	Editing *webhookEntry
}

var hookFields = []string{hookFieldSession, hookFieldName, hookFieldSecret, hookFieldHeader, hookFieldPrefix}

func newWebhookForm(editing *webhookEntry, sessions []daemon.Session, current string) *webhookForm {
	f := &webhookForm{Form: forms.New(hookFields, hookFieldSecret), Sessions: sessions, Current: current, Chosen: current}
	f.Inputs[hookFieldSession].Placeholder = "type to filter"
	f.Inputs[hookFieldName].Placeholder = "github-deploys"
	f.Inputs[hookFieldHeader].SetValue(defaultSignatureHeader)
	f.Inputs[hookFieldPrefix].SetValue(defaultSignaturePrefix)
	f.Inputs[hookFieldSecret].Placeholder = "leave blank to generate one"
	f.Focus = 1 // the session already defaults to this one
	if editing != nil {
		hook := *editing
		f.Editing, f.Chosen, f.Focus = &hook, hook.Session, 2
		f.Inputs[hookFieldName].SetValue(hook.Name)
		f.Inputs[hookFieldHeader].SetValue(hook.Header)
		f.Inputs[hookFieldPrefix].SetValue(hook.Prefix)
		f.Inputs[hookFieldSecret].Placeholder = "stored · leave blank to keep it"
	} else {
		f.Follow("")
	}
	f.FocusField(f.current())
	return f
}

func (f *webhookForm) current() string { return hookFields[f.Focus] }

// update handles one key or paste; submit reports that the form should be saved.
func (f *webhookForm) update(msg tea.Msg) (submit bool, cmd tea.Cmd) {
	query := f.Inputs[hookFieldSession].Value()
	if key, ok := msg.(tea.KeyPressMsg); ok && f.current() == hookFieldSession && f.Step(query, key.String()) {
		return false, nil
	}
	firstField := 0
	if f.Editing != nil {
		firstField = 2
	}
	if submit, handled := f.Key(msg, hookFields, firstField); handled {
		return submit, nil
	}
	input := f.Inputs[f.current()]
	next, cmd := input.Update(msg)
	*input = next
	if f.current() == hookFieldSession {
		f.Follow(input.Value())
	}
	return false, cmd
}

// steps validates the form before preparing its webhook mutations.
func (f *webhookForm) steps() ([]daemon.WebhookRequest, string, error) {
	name, secret, header, prefix := f.Value(hookFieldName), f.Value(hookFieldSecret), f.Value(hookFieldHeader), f.Value(hookFieldPrefix)
	if err := f.validate(name, secret, header, prefix); err != nil {
		return nil, "", err
	}
	if f.Editing == nil {
		steps := []daemon.WebhookRequest{{Action: daemon.WebhookCreate, SessionID: f.Chosen, Name: name, Secret: secret, Header: header, Prefix: prefix}}
		return steps, "added " + name + " · wakes " + f.Label(), nil
	}
	var steps []daemon.WebhookRequest
	if !strings.EqualFold(header, f.Editing.Header) || prefix != f.Editing.Prefix {
		steps = append(steps, daemon.WebhookRequest{Action: daemon.WebhookSignature, HookID: f.Editing.ID, Header: header, Prefix: prefix})
	}
	if secret != "" {
		steps = append(steps, daemon.WebhookRequest{Action: daemon.WebhookRotate, HookID: f.Editing.ID, Secret: secret})
	}
	return steps, "saved " + f.Editing.Name, nil
}

func (f *webhookForm) validate(name, secret, header, prefix string) error {
	switch {
	case f.Editing == nil && f.Chosen == "":
		return errors.New("choose the session this webhook will wake")
	case f.Editing == nil && !hookName.MatchString(name):
		return errors.New("name: 1–64 letters, digits, _ or -")
	case secret != "" && (len(secret) < 16 || len(secret) > 4096):
		if f.Editing != nil {
			return errors.New("secret: 16–4096 bytes, or blank to keep it")
		}
		return errors.New("secret: 16–4096 bytes, or blank to generate")
	case !hookHeader.MatchString(header):
		return errors.New("header: 1–64 letters, digits or -")
	case len(prefix) > 32 || strings.ContainsAny(prefix, "\r\n"):
		return errors.New("prefix: at most 32 bytes, no newlines")
	}
	return nil
}

// view is the form's rows; its keys are the footer.
func (f *webhookForm) view(width int, pick *terminalui.RowPick) []string {
	title := "add webhook"
	if f.Editing != nil {
		title = "edit " + f.Editing.Name
	}
	f.Fit(width - 14)
	rows := []string{chrome.DefaultStyles.Bold.Render(title)}
	indent := strings.Repeat(" ", 13)
	for i, key := range hookFields {
		value := f.Inputs[key].View()
		switch {
		case key == hookFieldSession && f.Editing != nil:
			value = chrome.DefaultStyles.Faint.Render(f.Label())
		case key == hookFieldSession && i != f.Focus:
			value = f.Label()
		case key == hookFieldName && f.Editing != nil:
			value = chrome.DefaultStyles.Faint.Render(f.Editing.Name)
		}
		if f.Editing == nil || i >= 2 {
			pick.Row(len(rows), i, f.Focus)
		}
		rows = append(rows, forms.Row(i == f.Focus, key, 11, value, width))
		if key == hookFieldSession && i == f.Focus {
			rows = append(rows, f.Rows(f.Inputs[hookFieldSession].Value(), indent, width)...)
		}
	}
	return rows
}

// footer explains the focused field and offers the keys every form shares.
func (f *webhookForm) footer(render chrome.FooterRenderer, width int) string {
	move := chrome.TabArrowKeys
	var own []chrome.Hint
	var note string
	switch f.current() {
	case hookFieldSession:
		move = chrome.TabKeys
		note, own = "which session deliveries wake", []chrome.Hint{{Key: chrome.VerticalKeys, Does: "choose"}}
	case hookFieldName:
		note = "letters, digits, _ or -"
	case hookFieldSecret:
		note = "16+ bytes from the sender, or blank to generate one"
		if f.Editing != nil {
			note = "enter a new secret to replace the stored one"
		}
	case hookFieldHeader:
		note = "the header the sender signs with · GitHub uses x-hub-signature-256"
	case hookFieldPrefix:
		note = "text before the hex digest · blank for none"
	}
	keys := make([]chrome.Hint, 0, len(own)+4)
	keys = append(keys, own...)
	keys = append(keys, chrome.Hint{Key: "esc", Does: "cancel"}, chrome.Hint{Key: "ctrl+s", Does: "save"}, chrome.Hint{Key: "enter", Does: "next"}, chrome.Hint{Key: move, Does: "move"})
	return render(width, keys, chrome.DefaultStyles.Faint.Render(note), false)
}

const (
	hookFieldSession = "session"
	hookFieldName    = "name"
	hookFieldSecret  = "secret"
	hookFieldHeader  = "header"
	hookFieldPrefix  = "prefix"
)

var (
	hookName   = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
	hookHeader = regexp.MustCompile(`^[A-Za-z0-9-]{1,64}$`)
)
