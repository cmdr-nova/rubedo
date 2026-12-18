package accounts

import (
	"cmp"
	"context"
	"errors"
	"maps"
	"slices"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/terminalclient/chrome"
	"albedo/cli/internal/terminalclient/widgets"
	"albedo/cli/internal/terminalui"
	"albedo/cli/internal/tui/screens/screenstate"
	"albedo/cli/internal/tui/screens/settings/forms"

	tea "charm.land/bubbletea/v2"
)

// agentForm sets up how a profile starts the external agent that runs its
// turns, on one screen. Nothing is saved until the form is: a new profile's
// agent is asked for its models next, and an edited one is saved as it stands.
type agentForm struct {
	forms.Form

	// saved are the variables the profile holds, so one the form no longer
	// names is removed when the profile is saved.
	saved map[string]*config.AgentValue
	// Mode and Models are what the profile holds written by hand in
	// config.json. No field edits them, and saving keeps them.
	Mode   string
	Models []string
	// Name is the profile; Editing says it is saved already.
	Name string
	// Flavor is config.AgentAntigravity, or empty for any other agent.
	Flavor string
	// Fallback is the profile chosen from Fallbacks, or empty for none.
	Fallback  string
	Fallbacks []string
	// Problem is why the agent could not be asked for its models, shown
	// under the fields until the form is submitted again.
	Problem string
	Editing bool
}

const (
	agentCommand  = "command"
	agentKind     = "agent"
	agentEnv      = "environment"
	agentFallback = "fallback"
)

var agentFields = []string{agentCommand, agentKind, agentEnv, agentFallback}

// agentSignIn says where an agent's credentials come from, since no step
// of the form asks for any.
const agentSignIn = "The agent keeps its own sign-in, and albedo keeps no key or account for it. Saving asks the agent which models it has. One that is not signed in opens its sign-in in a browser on the daemon's machine. " + agentSecrets

// agentEditing is agentSignIn for a saved setup, whose form saves without
// asking the agent anything.
const agentEditing = "The agent keeps its own sign-in, and albedo keeps no key or account for it. The setup keeps its model, and the model picker lists what the agent has. " + agentSecrets

const agentSecrets = "Write a secret the agent needs as KEY=$VAR, which the daemon reads from its own environment."

// newAgentForm starts from agent, offering fallbacks as the profiles that
// can send the session's own requests.
func newAgentForm(name string, editing bool, agent config.Agent, fallbacks []string) *agentForm {
	f := &agentForm{
		Name: name, Editing: editing, Flavor: agent.Flavor, Fallback: agent.Fallback, Fallbacks: fallbacks, saved: agent.Env,
		Mode: agent.Mode, Models: agent.Models,
		Form: forms.New([]string{agentCommand, agentEnv}),
	}
	if agent.Fallback != "" && !slices.Contains(fallbacks, agent.Fallback) {
		f.Fallbacks = append(slices.Clone(fallbacks), agent.Fallback)
	}
	if len(agent.Command) > 0 {
		f.Inputs[agentCommand].SetValue(forms.JoinCommand(agent.Command[0], agent.Command[1:]))
	}
	f.Inputs[agentCommand].Placeholder = "agy acp"
	f.Inputs[agentEnv].SetValue(agentEnvText(agent.Env))
	f.Inputs[agentEnv].Placeholder = "KEY=value KEY=$VAR (optional)"
	f.FocusField(f.current())
	return f
}

// agentEnvText writes variables the way the form reads them, in name order.
func agentEnvText(env map[string]*config.AgentValue) string {
	var entries []string
	for _, name := range slices.Sorted(maps.Keys(env)) {
		switch value := env[name]; {
		case value == nil:
		case value.FromEnv:
			entries = append(entries, name+"=$"+value.Value)
		default:
			entries = append(entries, forms.QuoteArg(name+"="+value.Value))
		}
	}
	return strings.Join(entries, " ")
}

func (f *agentForm) current() string { return agentFields[min(f.Focus, len(agentFields)-1)] }

// update handles one key or paste; submit reports that the form is complete.
func (f *agentForm) update(msg tea.Msg) (submit bool, cmd tea.Cmd) {
	if submit, handled := f.Key(msg, agentFields, 0); handled {
		return submit, nil
	}
	switch f.current() {
	case agentKind:
		if forms.IsToggleKey(msg) {
			f.Flavor = map[string]string{"": config.AgentAntigravity, config.AgentAntigravity: ""}[f.Flavor]
		}
		return false, nil
	case agentFallback:
		f.cycleFallback(msg)
		return false, nil
	}
	input := f.Inputs[f.current()]
	next, cmd := input.Update(msg)
	*input = next
	return false, cmd
}

// cycleFallback steps through no fallback and each profile that can be one.
func (f *agentForm) cycleFallback(msg tea.Msg) {
	key, ok := msg.(tea.KeyPressMsg)
	if !ok {
		return
	}
	step := map[string]int{"left": -1, "right": 1, "space": 1}[key.String()]
	if step == 0 {
		return
	}
	choices := append([]string{""}, f.Fallbacks...)
	at := max(0, slices.Index(choices, f.Fallback))
	f.Fallback = choices[(at+step+len(choices))%len(choices)]
}

// agent is the form as a profile's agent, or what is wrong with an answer.
func (f *agentForm) agent() (config.Agent, error) {
	command, err := forms.SplitCommand(f.Inputs[agentCommand].Value())
	if err != nil || len(command) == 0 || strings.TrimSpace(command[0]) == "" {
		return config.Agent{}, errors.New("enter the command that starts the agent, such as agy acp")
	}
	entries, err := forms.SplitCommand(f.Inputs[agentEnv].Value())
	if err != nil {
		return config.Agent{}, errors.New("check the environment: " + err.Error())
	}
	var env map[string]*config.AgentValue
	if len(entries) > 0 || len(f.saved) > 0 {
		env = map[string]*config.AgentValue{}
	}
	for name := range f.saved {
		env[name] = nil
	}
	for _, entry := range entries {
		name, value, ok := strings.Cut(entry, "=")
		if !ok || !forms.EnvNamePattern.MatchString(name) {
			return config.Agent{}, errors.New("enter the environment as KEY=value or KEY=$VAR, separated by spaces")
		}
		if reference, found := strings.CutPrefix(value, "$"); found && forms.EnvNamePattern.MatchString(reference) {
			env[name] = &config.AgentValue{Value: reference, FromEnv: true}
		} else {
			env[name] = &config.AgentValue{Value: value}
		}
	}
	return config.Agent{Command: command, Env: env, Mode: f.Mode, Flavor: f.Flavor, Models: f.Models, Fallback: f.Fallback}, nil
}

// view is the form's rows and, beneath them, where the agent signs in.
func (f *agentForm) view(width int, pick *terminalui.RowPick) []string {
	f.Fit(width - 16)
	title := "add agent setup"
	if f.Editing {
		title = "edit " + f.Name
	}
	rows := []string{chrome.DefaultStyles.Bold.Render(title)}
	for i, key := range agentFields {
		var value string
		switch key {
		case agentKind:
			value = map[string]string{config.AgentAntigravity: "‹Antigravity›  other", "": " Antigravity  ‹other›"}[f.Flavor]
		case agentFallback:
			value = "‹" + cmp.Or(f.Fallback, "none") + "›"
			if len(f.Fallbacks) == 0 {
				value = chrome.DefaultStyles.Faint.Render("none · no other profile yet")
			}
		default:
			value = f.Inputs[key].View()
		}
		pad := 13
		if key == agentKind && f.Flavor == "" {
			pad = 12
		}
		pick.Row(len(rows), i, f.Focus)
		rows = append(rows, forms.Row(i == f.Focus, key, pad, value, width))
	}
	rows = append(rows, "")
	if f.Problem != "" {
		for _, line := range widgets.WrapText(f.Problem, max(1, width-2), 8) {
			rows = append(rows, chrome.DefaultStyles.Error.Render(line))
		}
		return rows
	}
	note := agentSignIn
	if f.Editing {
		note = agentEditing
	}
	return append(rows, widgets.PaneNote(note, max(1, width-2))...)
}

// footer explains the focused field and lists the form's keys.
func (f *agentForm) footer(render chrome.FooterRenderer, width int) string {
	var own []chrome.Hint
	note := ""
	switch f.current() {
	case agentCommand:
		note = "the program and its arguments"
	case agentKind:
		own = []chrome.Hint{{Key: chrome.HorizontalKeys, Does: "Antigravity or other"}}
		note = "agy takes albedo's prompt for its own"
	case agentEnv:
		note = "optional · KEY=$VAR reads the daemon's VAR"
	case agentFallback:
		own = []chrome.Hint{{Key: chrome.HorizontalKeys, Does: "choose"}}
		note = "writes titles, which the agent cannot"
	}
	return forms.Footer(render, note, width, own...)
}

// agentFallbacks are the saved profiles an agent profile can fall back to:
// every one but itself and other agents'.
func (m *Model) agentFallbacks() []string {
	var names []string
	for name, profile := range m.Profiles.Providers {
		if name != m.Name && profile.Agent == nil {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	return names
}

// askAgent opens the agent form on the draft's agent.
func (m *Model) askAgent() tea.Cmd {
	m.Step = StepAgent
	m.Error = ""
	m.Agent = newAgentForm(m.Name, m.Editing, *m.Draft.Agent, m.agentFallbacks())
	return nil
}

// agentKey routes a key to the open agent form. Esc leaves it for the list
// without saving, and a complete form moves on.
func (m *Model) agentKey(msg tea.KeyPressMsg) tea.Cmd {
	if msg.String() == "esc" {
		m.Agent, m.Error = nil, ""
		return m.backToChoose()
	}
	submit, cmd := m.Agent.update(msg)
	if !submit {
		return cmd
	}
	agent, err := m.Agent.agent()
	if err != nil {
		m.Error = err.Error()
		return nil
	}
	m.Error, m.Agent.Problem = "", ""
	m.Draft.Agent = &agent
	if m.Editing {
		m.Step = StepSaving
		return m.saveProviderCmd(m.Name, m.Draft)
	}
	return m.askAgentModel()
}

// askAgentModel asks which model a new agent profile starts on. The daemon
// asks the agent for its models, signing the person in through the agent
// when it wants that, and the list is shown once the agent answered.
func (m *Model) askAgentModel() tea.Cmd {
	m.Generation = screenstate.NextGeneration()
	m.Catalog, m.CatalogNote, m.CatalogNames, m.AgentWaiting = nil, "", nil, ""
	m.agentAsking = true
	m.Step = StepModels
	conn, ctx, name, extension, agent, gen := m.Conn, m.readCtx, m.Name, m.Draft.Extension, *m.Draft.Agent, m.Generation
	return func() tea.Msg {
		enquiry, err := daemon.BeginAgentEnquiry(ctx, conn, name, extension, agent)
		return agentEnquiryMsg{Gen: gen, Enquiry: enquiry, Err: err}
	}
}

// agentEnquiryMsg is how far the daemon got asking a new profile's agent.
type agentEnquiryMsg struct {
	Err     error
	Enquiry daemon.AgentEnquiry
	Gen     int
}

// agentEnquiryPollMsg says it is time to read the enquiry again.
type agentEnquiryPollMsg struct{ Gen int }

// handleAgentEnquiry follows the enquiry askAgentModel began: it waits while
// the agent is asked or signed in to, lists the models it answered, and goes
// back to the form with the reason when it could not be asked.
func (m *Model) handleAgentEnquiry(msg agentEnquiryMsg) (Model, tea.Cmd) {
	if msg.Gen != m.Generation || m.Step != StepModels || m.Draft.Agent == nil {
		return *m, nil
	}
	enquiry := msg.Enquiry
	m.agentAsking = msg.Err == nil && enquiry.Running()
	switch {
	case msg.Err != nil:
		return m.agentUnasked(msg.Err.Error())
	case enquiry.Running():
		m.AgentWaiting = enquiry.Message
		gen := msg.Gen
		return *m, tea.Tick(signInPollInterval, func(time.Time) tea.Msg { return agentEnquiryPollMsg{Gen: gen} })
	case enquiry.State != "answered":
		return m.agentUnasked(cmp.Or(enquiry.Message, "the agent was not asked"))
	}
	ids := make([]string, len(enquiry.Models))
	m.CatalogNames = make(map[string]string, len(enquiry.Models))
	for i, model := range enquiry.Models {
		ids[i] = model.ID
		m.CatalogNames[model.ID] = model.Name
	}
	note := ""
	if len(ids) == 0 {
		// Not every agent has a model setting: its model is then typed.
		note = "The agent named no models. Enter a model ID manually."
	}
	return m.handleModelsLoaded(loginModelsLoadedMsg{Models: ids, Note: note, Gen: msg.Gen})
}

// handleAgentAsked routes what asking a new profile's agent sends back: an
// answer from the daemon, or the tick to read the enquiry again.
func (m *Model) handleAgentAsked(msg tea.Msg) (Model, tea.Cmd) {
	switch msg := msg.(type) {
	case agentEnquiryPollMsg:
		return m.pollAgentEnquiry(msg)
	case agentEnquiryMsg:
		return m.handleAgentEnquiry(msg)
	}
	return *m, nil
}

// pollAgentEnquiry reads the enquiry again when its tick is still wanted.
func (m *Model) pollAgentEnquiry(msg agentEnquiryPollMsg) (Model, tea.Cmd) {
	if msg.Gen != m.Generation || m.Step != StepModels {
		return *m, nil
	}
	conn, ctx, name, gen := m.Conn, m.readCtx, m.Name, msg.Gen
	return *m, func() tea.Msg {
		enquiry, err := daemon.ReadAgentEnquiry(ctx, conn, name)
		return agentEnquiryMsg{Gen: gen, Enquiry: enquiry, Err: err}
	}
}

// agentUnasked goes back to the form, which says why the agent could not
// be asked and what to do about it.
func (m *Model) agentUnasked(why string) (Model, tea.Cmd) {
	m.Step = StepAgent
	m.Agent.Problem = why
	return *m, nil
}

// cancelAgentEnquiryCmd gives up the enquiry of the profile being set up
// when its agent has not answered, which ends a sign-in the agent waits for.
func (m *Model) cancelAgentEnquiryCmd() tea.Cmd {
	if !m.agentAsking {
		return nil
	}
	m.agentAsking = false
	conn, name := m.Conn, m.Name
	return func() tea.Msg {
		// Nothing waits for the answer: the daemon ends the enquiry by itself
		// when this did not reach it.
		_ = daemon.CancelAgentEnquiry(context.Background(), conn, name)
		return nil
	}
}

// agentAskingRows is what the list's place says while the agent is asked: that
// it is, and where to finish a sign-in the agent waits for.
func (m *Model) agentAskingRows(width int) []string {
	command := m.Draft.Agent.Command
	rows := []string{chrome.DefaultStyles.Faint.Render("asking " + forms.JoinCommand(command[0], command[1:]) + " which models it has…")}
	if m.AgentWaiting == "" {
		return rows
	}
	rows = append(rows, "")
	return append(rows, widgets.WrapText(m.AgentWaiting, max(1, width-2), 8)...)
}

// agentList is the open form in the list's place, clipped to its rows.
func (m *Model) agentList(width, height int, pick *terminalui.RowPick) []string {
	rows := widgets.Inset(m.Agent.view(width-1, pick))
	return rows[:min(len(rows), height)]
}

// agentFooter is the form's keys under an error it could not save with.
func (m *Model) agentFooter(render chrome.FooterRenderer, width int) string {
	keys := m.Agent.footer(render, width)
	if m.Error == "" {
		return keys
	}
	return " " + chrome.DefaultStyles.Error.Render(m.Error) + "\n" + keys
}

// agentFacts are what an agent profile's pane says in place of a key or an
// account.
func agentFacts(agent config.Agent) []loginFact {
	facts := []loginFact{{"agent", forms.JoinCommand(agent.Command[0], agent.Command[1:])}, {"signs in", "by itself"}}
	if agent.Flavor != "" {
		facts = append(facts, loginFact{"kind", agent.Flavor})
	}
	if agent.Mode != "" {
		facts = append(facts, loginFact{"mode", agent.Mode})
	}
	if len(agent.Env) > 0 {
		facts = append(facts, loginFact{"environment", strings.Join(slices.Sorted(maps.Keys(agent.Env)), ", ")})
	}
	return append(facts, loginFact{"fallback", cmp.Or(agent.Fallback, "none")})
}
