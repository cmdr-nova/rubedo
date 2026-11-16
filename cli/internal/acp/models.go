package acp

import (
	"errors"
	"slices"
	"strconv"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

// applySessionModel replaces generic catalog facts with what this session's
// provider actually reports. A failed read leaves the generic facts in place.
func applySessionModel(models *app.ACPModels, scoped app.ACPModel, err error) {
	if err != nil || scoped.ID == "" {
		return
	}
	if models.Efforts == nil {
		models.Efforts = map[string][]string{}
	}
	if models.ContextOptions == nil {
		models.ContextOptions = map[string][]int{}
	}
	if scoped.Efforts != nil {
		models.Efforts[scoped.ID] = scoped.Efforts
	}
	if len(scoped.Windows) > 0 {
		models.ContextOptions[scoped.ID] = scoped.Windows
	}
}

func modelOptions(models app.ACPModels) []map[string]any {
	configuration := []map[string]any{}
	if len(models.Available) > 0 {
		options := make([]map[string]string, 0, len(models.Available))
		for _, model := range models.Available {
			options = append(options, map[string]string{"value": model, "name": model})
		}
		configuration = append(configuration, map[string]any{
			"id": "model", "name": "Model", "category": "model", "type": "select",
			"currentValue": models.Current, "options": options,
		})
	}
	// Inherit and model-default are valid for every model, even one whose
	// catalogue lists no reasoning levels. Keeping the option in that case is
	// what lets the editor see the session's saved effort at all; the model's
	// own levels extend the same choice.
	options := []map[string]string{
		{"value": "inherit", "name": "Inherit"},
		{"value": "default", "name": "Default"},
	}
	seen := map[string]bool{"inherit": true, "default": true}
	for _, effort := range models.Efforts[models.Current] {
		if !seen[effort] {
			options = append(options, map[string]string{"value": effort, "name": effort})
			seen[effort] = true
		}
	}
	current := models.CurrentEffort
	if current == "" {
		current = "inherit"
	}
	if !seen[current] {
		options = append(options, map[string]string{"value": current, "name": current})
	}
	configuration = append(configuration, map[string]any{
		"id": "effort", "name": "Reasoning effort", "category": "thought_level",
		"type": "select", "currentValue": current, "options": options,
	})
	windows := models.ContextOptions[models.Current]
	if len(windows) == 0 {
		return append(configuration, strategyOption(models))
	}
	currentWindow := 0
	if models.CurrentContextWindow != nil {
		currentWindow = *models.CurrentContextWindow
	}
	windowOptions := make([]map[string]string, 0, len(windows)+1)
	if currentWindow == 0 {
		// Zero is what the adapter reports when no window is saved; it must be
		// an offered value so currentValue stays inside its own options.
		windowOptions = append(windowOptions, map[string]string{"value": "0", "name": "Automatic"})
	}
	for _, tokens := range windows {
		windowOptions = append(windowOptions, map[string]string{
			"value": strconv.Itoa(tokens), "name": strconv.Itoa(tokens) + " tokens",
		})
	}
	if !slices.Contains(windows, currentWindow) && currentWindow > 0 {
		windowOptions = append(windowOptions, map[string]string{
			"value": strconv.Itoa(currentWindow), "name": strconv.Itoa(currentWindow) + " tokens",
		})
	}
	configuration = append(configuration, map[string]any{
		"id": "contextWindow", "name": "Context window", "category": "model_config",
		"type": "select", "currentValue": strconv.Itoa(currentWindow), "options": windowOptions,
	})
	return append(configuration, strategyOption(models))
}

func strategyOption(models app.ACPModels) map[string]any {
	strategyOptions := []map[string]string{{"value": "auto", "name": "Automatic"}}
	currentStrategy := models.CurrentStrategy
	if currentStrategy == "" {
		currentStrategy = "auto"
	}
	seenStrategy := map[string]bool{"auto": true}
	for _, strategy := range models.Strategies {
		if !seenStrategy[strategy] {
			strategyOptions = append(strategyOptions, map[string]string{"value": strategy, "name": strategy})
			seenStrategy[strategy] = true
		}
	}
	if !seenStrategy[currentStrategy] {
		strategyOptions = append(strategyOptions, map[string]string{"value": currentStrategy, "name": currentStrategy})
	}
	return map[string]any{
		"id": "compactionStrategy", "name": "Compaction strategy", "category": "model_config",
		"type": "select", "currentValue": currentStrategy, "options": strategyOptions,
	}
}

func (a *adapter) setConfigOption(message request) {
	var params struct {
		SessionID string `json:"sessionId"`
		ConfigID  string `json:"configId"`
		Value     string `json:"value"`
	}
	if decodeParams(message.Params, &params) != nil || params.Value == "" {
		a.respond(message.ID, nil, problem(-32602, "invalid_params", "A config id and value are required"))
		return
	}
	if params.ConfigID != "model" && params.ConfigID != "effort" && params.ConfigID != "contextWindow" && params.ConfigID != "compactionStrategy" {
		a.respond(message.ID, nil, problem(-32602, "invalid_params", "Unknown config option"))
		return
	}
	a.mu.Lock()
	current := a.sessions[params.SessionID]
	a.mu.Unlock()
	if current == nil {
		a.respond(message.ID, nil, problem(-32002, "session_not_found", "Session is not attached"))
		return
	}
	current.mu.Lock()
	if current.observation == uncertain || current.ctx.Err() != nil {
		current.mu.Unlock()
		a.respond(message.ID, nil, problem(-32603, "observation_uncertain", "Resume the session before changing its configuration"))
		return
	}
	if current.turnPendingLocked() {
		current.mu.Unlock()
		a.respond(message.ID, nil, problem(-32602, "busy", "Wait for the current turn before changing its configuration"))
		return
	}
	if !validConfigValue(current.models, params.ConfigID, params.Value) {
		current.mu.Unlock()
		a.respond(message.ID, nil, problem(-32602, "invalid_params", "Choose an offered value"))
		return
	}
	if params.ConfigID == "contextWindow" && params.Value == "0" {
		// Automatic is already in force; no backend write is needed.
		options := modelOptions(current.models)
		current.mu.Unlock()
		a.respond(message.ID, map[string]any{"configOptions": options}, nil)
		return
	}
	var windowTokens int
	if params.ConfigID == "contextWindow" {
		parsed, parseErr := strconv.Atoi(params.Value)
		if parseErr != nil || parsed <= 0 {
			current.mu.Unlock()
			a.respond(message.ID, nil, problem(-32602, "invalid_params", "Context window must be a positive integer"))
			return
		}
		windowTokens = parsed
	}
	if params.ConfigID == "compactionStrategy" && params.Value == "auto" {
		options := modelOptions(current.models)
		current.mu.Unlock()
		a.respond(message.ID, map[string]any{"configOptions": options}, nil)
		return
	}
	current.observation = preparing
	current.mu.Unlock()
	var models app.ACPModels
	var err error
	switch params.ConfigID {
	case "model":
		models, err = a.backend.SetModel(current.ctx, current.id, params.Value)
	case "effort":
		models, err = a.backend.SetEffort(current.ctx, current.id, params.Value)
	case "contextWindow":
		models, err = a.backend.SetContextWindow(current.ctx, current.id, windowTokens)
	case "compactionStrategy":
		models, err = a.backend.SetCompactionStrategy(current.ctx, current.id, params.Value)
	}
	current.mu.Lock()
	defer current.mu.Unlock()
	if current.observation == preparing {
		if current.ctx.Err() != nil {
			current.fail("observation_uncertain", "Session closed while changing configuration")
		} else {
			current.observation = observing
		}
	}
	if current.observation == uncertain {
		a.respond(message.ID, nil, problem(-32603, "observation_uncertain", "Resume the session before changing its configuration"))
		return
	}
	if err != nil {
		if _, uncertain := errors.AsType[*daemon.UncertainOutcomeError](err); uncertain {
			current.fail("observation_uncertain", "Session configuration may have changed; resume the session")
		}
		a.respond(message.ID, nil, err)
		return
	}
	strategies, currentStrategy := models.Strategies, models.CurrentStrategy
	if models.Available == nil {
		models = current.models.WithCurrent(models.Current)
	}
	if models.Current == "" {
		models.Current = current.models.Current
	}
	if strategies != nil {
		models.Strategies = strategies
	}
	if currentStrategy != "" {
		models.CurrentStrategy = currentStrategy
	}
	if models.Efforts == nil {
		models.Efforts = current.models.Efforts
	}
	if models.ContextOptions == nil {
		models.ContextOptions = current.models.ContextOptions
	}
	if models.CurrentEffort == "" {
		models.CurrentEffort = current.models.CurrentEffort
	}
	if models.CurrentContextWindow == nil {
		models.CurrentContextWindow = current.models.CurrentContextWindow
	}
	scoped, scopedErr := a.backend.SessionModel(current.ctx, current.id, models.Current)
	applySessionModel(&models, scoped, scopedErr)
	if params.ConfigID == "effort" {
		models.CurrentEffort = params.Value
	}
	current.models = models
	if params.ConfigID == "model" || params.ConfigID == "contextWindow" {
		current.invalidateContextWindowLocked()
	}
	options := modelOptions(models)
	current.update(map[string]any{"sessionUpdate": "config_option_update", "configOptions": options})
	a.respond(message.ID, map[string]any{"configOptions": options}, nil)
}

func validConfigValue(models app.ACPModels, id, value string) bool {
	if id == "model" {
		return slices.Contains(models.Available, value)
	}
	if id == "compactionStrategy" {
		return value == "auto" || slices.Contains(models.Strategies, value)
	}
	if id == "contextWindow" {
		if value == "0" {
			return models.CurrentContextWindow == nil
		}
		tokens, err := strconv.Atoi(value)
		if err != nil || tokens <= 0 {
			return false
		}
		if models.CurrentContextWindow != nil && *models.CurrentContextWindow == tokens {
			return true
		}
		return slices.Contains(models.ContextOptions[models.Current], tokens)
	}
	if value == "inherit" || value == "default" {
		return true
	}
	return slices.Contains(models.Efforts[models.Current], value)
}
