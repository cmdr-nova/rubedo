package discord

import (
	"errors"
	"regexp"
	"strings"

	"albedo/cli/internal/tui/screens/settings/forms"

	"albedo/cli/internal/terminalclient/widgets"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui"

	"albedo/cli/internal/terminalclient/chrome"

	tea "charm.land/bubbletea/v2"
)

// discordForm adds a session's bot or edits one on a single screen: its
// name, the session it speaks for, its token, and the Discord user it
// belongs to. The session is fixed once the bot exists, and the stored token
// is never shown; a new one replaces it.
type discordForm struct {
	forms.Form
	forms.SessionChoice

	// Editing is the bot the draft is based on, whose ETag a save sends and
	// against which a field counts as edited; nil for a new bot.
	Editing *daemon.DiscordBot
	// Conflicts are the edited fields another client also changed, which the
	// form keeps as typed after a refused save moved it onto the bot.
	Conflicts []string
	// rebase moves this form onto the bot as the next load reads it, after
	// the daemon refused its save made against an older copy.
	rebase bool
}

var discordFields = []string{discordFieldName, discordFieldSession, discordFieldToken, discordFieldOwner}

func newDiscordForm(editing *daemon.DiscordBot, choice forms.SessionChoice) *discordForm {
	f := &discordForm{Form: forms.New(discordFields, discordFieldToken), SessionChoice: choice}
	f.Inputs[discordFieldName].Placeholder = "albedo"
	f.Inputs[discordFieldSession].Placeholder = "type to filter"
	f.Inputs[discordFieldToken].Placeholder = "paste the bot token"
	f.Inputs[discordFieldOwner].Placeholder = "e.g. 80351110224678912"
	if editing != nil {
		bot := *editing
		f.Editing, f.Chosen = &bot, bot.SessionID
		f.Inputs[discordFieldName].SetValue(bot.Name)
		f.Inputs[discordFieldOwner].SetValue(bot.OwnerID)
		f.Inputs[discordFieldToken].Placeholder = "stored · paste a new one to replace it"
	}
	f.FocusField(f.current())
	return f
}

func (f *discordForm) current() string { return discordFields[f.Focus] }

// update handles one key or paste; submit reports that the form should be saved.
func (f *discordForm) update(msg tea.Msg) (submit bool, cmd tea.Cmd) {
	query := f.Inputs[discordFieldSession].Value()
	if key, ok := msg.(tea.KeyPressMsg); ok && f.current() == discordFieldSession && f.Step(query, key.String()) {
		return false, nil
	}
	if submit, handled := f.Key(msg, discordFields, 0); handled {
		if f.Editing != nil && f.current() == discordFieldSession {
			// The session is fixed; step over it the way the key moved.
			f.Key(msg, discordFields, 0)
		}
		return submit, nil
	}
	input := f.Inputs[f.current()]
	next, cmd := input.Update(msg)
	*input = next
	if f.current() == discordFieldSession {
		f.Follow(input.Value())
	}
	return false, cmd
}

// shared is a field the form edits and the bot stores: its value there.
var shared = map[string]func(daemon.DiscordBot) string{
	discordFieldName:  func(b daemon.DiscordBot) string { return b.Name },
	discordFieldOwner: func(b daemon.DiscordBot) string { return b.OwnerID },
}

// edited reports a stored field typed away from the bot the draft is based on.
func (f *discordForm) edited(key string) bool {
	return f.Value(key) != shared[key](*f.Editing)
}

// collides reports an edited field that fresh also changed, to another value.
// refusedSave keeps an edited draft ready to rebase after a stale save.
func (f *discordForm) refusedSave() bool {
	if f.Editing == nil {
		return false
	}
	f.rebase = true
	return true
}

// follow updates a draft from a fresh bot, reporting conflicts after a rebase.
func (f *discordForm) followBot(fresh daemon.DiscordBot) string {
	var notice string
	if fresh.ETag != f.Editing.ETag && (f.rebase || !f.collides(fresh)) {
		f.move(fresh)
		if f.rebase && len(f.Conflicts) > 0 {
			labels := make([]string, len(f.Conflicts))
			for i, key := range f.Conflicts {
				labels[i] = discordFieldLabels[key]
			}
			notice = "Also changed elsewhere: " + strings.Join(labels, ", ") + ". What you typed is kept; save again to replace it."
		}
	}
	f.rebase = false
	return notice
}

func (f *discordForm) collides(fresh daemon.DiscordBot) bool {
	return len(f.collisions(fresh)) > 0
}

func (f *discordForm) collisions(fresh daemon.DiscordBot) []string {
	var keys []string
	for _, key := range []string{discordFieldName, discordFieldOwner} {
		was, now := shared[key](*f.Editing), shared[key](fresh)
		if f.edited(key) && now != was && now != f.Value(key) {
			keys = append(keys, key)
		}
	}
	if fresh.ETag != f.Editing.ETag && f.Value(discordFieldToken) != "" {
		keys = append(keys, discordFieldToken)
	}
	return keys
}

// move bases the draft on fresh: a field left as it was takes fresh's value,
// and an edited one keeps what was typed. Conflicts are the edited fields
// fresh changed too.
func (f *discordForm) move(fresh daemon.DiscordBot) {
	f.Conflicts = f.collisions(fresh)
	for _, key := range []string{discordFieldName, discordFieldOwner} {
		if !f.edited(key) {
			f.Inputs[key].SetValue(shared[key](fresh))
		}
	}
	f.Editing = &fresh
}

// create is the new bot the form describes, once it is valid.
func (f *discordForm) create() (daemon.DiscordBotCreate, error) {
	name, token, owner := f.Value(discordFieldName), f.Value(discordFieldToken), f.Value(discordFieldOwner)
	switch {
	case !validDiscordName(name):
		return daemon.DiscordBotCreate{}, errors.New("name: 1–64 characters")
	case f.Chosen == "":
		return daemon.DiscordBotCreate{}, errors.New("choose the session this bot speaks for")
	case !discordToken.MatchString(token):
		return daemon.DiscordBotCreate{}, errors.New("token: paste the bot token from the developer portal (three parts joined by dots)")
	case !discordUserID.MatchString(owner):
		return daemon.DiscordBotCreate{}, errors.New("your Discord user ID: 17–20 digits")
	}
	return daemon.DiscordBotCreate{SessionID: f.Chosen, Name: name, Token: token, OwnerID: owner}, nil
}

// patch is what the form changes on the bot; changed is false when nothing changed.
func (f *discordForm) patch() (daemon.DiscordBotPatch, bool, error) {
	name, token, owner := f.Value(discordFieldName), f.Value(discordFieldToken), f.Value(discordFieldOwner)
	switch {
	case !validDiscordName(name):
		return daemon.DiscordBotPatch{}, false, errors.New("name: 1–64 characters")
	case token != "" && !discordToken.MatchString(token):
		return daemon.DiscordBotPatch{}, false, errors.New("token: three parts joined by dots, or blank to keep the stored one")
	case !discordUserID.MatchString(owner):
		return daemon.DiscordBotPatch{}, false, errors.New("your Discord user ID: 17–20 digits")
	}
	// Only the edited fields: one left as it was never replaces a change
	// another client made to it.
	patch := daemon.DiscordBotPatch{}
	changed := false
	if f.edited(discordFieldName) {
		patch.Name, changed = protocol.SetPatch(name), true
	}
	if token != "" {
		patch.Token, changed = protocol.SetPatch(token), true
	}
	if f.edited(discordFieldOwner) {
		patch.OwnerID, changed = protocol.SetPatch(owner), true
	}
	if !changed {
		return daemon.DiscordBotPatch{}, false, nil
	}
	return patch, true, nil
}

// view is the form's rows, with the focused field's help under it; its keys
// are the footer.
func (f *discordForm) view(width int, pick *terminalui.RowPick) []string {
	title := "add a discord bot"
	if f.Editing != nil {
		title = "edit " + f.Editing.Name
	}
	f.Fit(width - 17)
	rows := []string{chrome.DefaultStyles.Bold.Render(title)}
	indent := strings.Repeat(" ", 16)
	for i, key := range discordFields {
		value := f.fieldView(i, key)
		f.recordFieldPick(pick, len(rows), i, key)
		rows = append(rows, forms.Row(i == f.Focus, discordFieldLabels[key], 14, value, width))
		if i == f.Focus {
			rows = append(rows, f.focusedFieldRows(key, indent, width)...)
		}
	}
	return rows
}

func (f *discordForm) fieldView(index int, key string) string {
	if key != discordFieldSession {
		return f.Inputs[key].View()
	}
	if f.Editing != nil {
		return chrome.DefaultStyles.Faint.Render(f.Label())
	}
	if index != f.Focus {
		return f.Label()
	}
	return f.Inputs[key].View()
}

func (f *discordForm) recordFieldPick(pick *terminalui.RowPick, rowIndex, fieldIndex int, key string) {
	if f.Editing == nil {
		pick.Row(rowIndex, fieldIndex, f.Focus)
		return
	}
	if key == discordFieldSession {
		return
	}
	// Editing skips the fixed session field in either direction.
	pos, focus := fieldIndex, f.Focus
	for j, candidate := range discordFields {
		if candidate != discordFieldSession {
			continue
		}
		if j < fieldIndex {
			pos--
		}
		if j < f.Focus {
			focus--
		}
	}
	pick.Row(rowIndex, pos, focus)
}

func (f *discordForm) focusedFieldRows(key, indent string, width int) []string {
	var rows []string
	if key == discordFieldSession && f.Editing == nil {
		rows = append(rows, f.Rows(f.Inputs[discordFieldSession].Value(), indent, width)...)
	}
	for _, line := range widgets.WrapText(f.help(), max(1, width-len(indent)), 3) {
		rows = append(rows, indent+chrome.DefaultStyles.Faint.Render(line))
	}
	return rows
}

// help explains the focused field where to find what it asks for.
func (f *discordForm) help() string {
	switch f.current() {
	case discordFieldName:
		return "what you call this bot here; Discord shows the name set in the developer portal"
	case discordFieldSession:
		return "This session reads channels and DMs and replies through the bot. Each session can have one bot."
	case discordFieldToken:
		if f.Editing != nil {
			return "blank keeps the stored token; a new one restarts the bot"
		}
		return "discord.com/developers/applications → your app → Bot → Reset Token; turn on Message Content Intent on the same page"
	}
	return "you can always DM the bot. Discord → Settings → Advanced → Developer Mode, then right-click yourself → Copy User ID"
}

// footer offers the keys every form shares, and ↑↓ on the session picker.
func (f *discordForm) footer(render chrome.FooterRenderer, width int) string {
	move := chrome.TabArrowKeys
	var keys []chrome.Hint
	if f.current() == discordFieldSession && f.Editing == nil {
		move = chrome.TabKeys
		keys = append(keys, chrome.Hint{Key: chrome.VerticalKeys, Does: "choose"})
	}
	keys = append(keys, chrome.Hint{Key: "ctrl+s", Does: "save"}, chrome.Hint{Key: "enter", Does: "next"}, chrome.Hint{Key: move, Does: "move"}, chrome.Hint{Key: "esc", Does: "cancel"})
	return render(width, keys, "", false)
}

// discordPersonForm lets one more person DM the bot: their user ID, and a
// name to know them by, which Discord fills in when left blank.
type discordPersonForm struct {
	forms.Form
}

var personFields = []string{discordFieldUser, discordFieldNick}

func newDiscordPersonForm() *discordPersonForm {
	f := &discordPersonForm{Form: forms.New(personFields)}
	f.Inputs[discordFieldUser].Placeholder = "e.g. 80351110224678912"
	f.Inputs[discordFieldNick].Placeholder = "optional · looked up on Discord when blank"
	f.FocusField(discordFieldUser)
	return f
}

func (f *discordPersonForm) update(msg tea.Msg) (submit bool, cmd tea.Cmd) {
	if submit, handled := f.Key(msg, personFields, 0); handled {
		return submit, nil
	}
	input := f.Inputs[personFields[f.Focus]]
	next, cmd := input.Update(msg)
	*input = next
	return false, cmd
}

// person is the user ID and name to allow, once valid.
func (f *discordPersonForm) person() (id, name string, err error) {
	id, name = f.Value(discordFieldUser), f.Value(discordFieldNick)
	switch {
	case !discordUserID.MatchString(id):
		return "", "", errors.New("user ID: 17–20 digits (Developer Mode → right-click them → Copy User ID)")
	case len([]rune(name)) > 64:
		return "", "", errors.New("name: at most 64 characters")
	}
	return id, name, nil
}

func (f *discordPersonForm) view(width int, pick *terminalui.RowPick) []string {
	f.Fit(width - 17)
	rows := []string{chrome.DefaultStyles.Bold.Render("let someone DM this bot")}
	for i, key := range personFields {
		pick.Row(len(rows), i, f.Focus)
		rows = append(rows, forms.Row(i == f.Focus, discordFieldLabels[key], 14, f.Inputs[key].View(), width))
	}
	note := "Turn on Developer Mode in Discord (Settings → Advanced), right-click them → Copy User ID."
	rows = append(rows, "")
	for _, line := range widgets.WrapText(note, max(1, width-2), 3) {
		rows = append(rows, "  "+chrome.DefaultStyles.Faint.Render(line))
	}
	return rows
}

func (f *discordPersonForm) footer(render chrome.FooterRenderer, width int) string {
	return render(width, []chrome.Hint{{Key: "ctrl+s", Does: "allow"}, {Key: "enter", Does: "next"}, {Key: chrome.TabArrowKeys, Does: "move"}, {Key: "esc", Does: "cancel"}}, "", false)
}

func validDiscordName(name string) bool {
	n := len([]rune(name))
	return n >= 1 && n <= 64
}

const (
	discordFieldName    = "name"
	discordFieldSession = "session"
	discordFieldToken   = "token"
	discordFieldOwner   = "owner"
	discordFieldUser    = "user"
	discordFieldNick    = "nick"
)

var discordFieldLabels = map[string]string{
	discordFieldName:    "name",
	discordFieldSession: "session",
	discordFieldToken:   "bot token",
	discordFieldOwner:   "your user ID",
	discordFieldUser:    "user ID",
	discordFieldNick:    "name",
}

var (
	discordToken  = regexp.MustCompile(`^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$`)
	discordUserID = regexp.MustCompile(`^[0-9]{17,20}$`)
)
