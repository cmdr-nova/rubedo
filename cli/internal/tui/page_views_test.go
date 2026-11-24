package tui

// Standalone screen views for the state gallery. The application paints mounted pages in Client.View.
func (m CapabilityPageModel) View() string   { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m WebhooksPageModel) View() string     { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m DiscordPageModel) View() string      { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m ConfigPageModel) View() string       { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m FolderPicker) View() string          { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m PageViewModel) View() string         { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m ModelPickerModel) View() string      { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m *SessionViewer) View() string        { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m TreePickerModel) View() string       { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m ExtensionPickerModel) View() string  { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m ContextInspectorModel) View() string { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m UsageModel) View() string            { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m QuotaModel) View() string            { return m.Page().Render(m.Width, m.Height, pageTheme()) }
func (m LoginModel) View() string            { return m.overlay(m.Page().Render(m.Width, m.Height, pageTheme())) }
