package acp

import (
	"context"
	"encoding/json"
	"strconv"
	"testing"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

func optionByID(options []option, id settingID) option {
	for _, candidate := range options {
		if candidate.ID == id {
			return candidate
		}
	}
	return option{}
}

func values(offered option) []string {
	result := make([]string, 0, len(offered.Choices))
	for _, candidate := range offered.Choices {
		result = append(result, candidate.Value)
	}
	return result
}

func equalValues(left, right []string) bool {
	if len(left) != len(right) {
		return false
	}
	for index := range left {
		if left[index] != right[index] {
			return false
		}
	}
	return true
}

func TestConfigOptionsReportTheSessionCatalogue(t *testing.T) {
	window := 200000
	options := configOptions(app.ACPSettings{
		Models:     []string{"fixture/model", "other/model"},
		Model:      "fixture/model",
		Efforts:    map[string][]string{"fixture/model": {"low", "high"}},
		Effort:     "high",
		Windows:    map[string][]int{"fixture/model": {100000, window, 980_000}},
		Window:     &window,
		Strategies: []string{"rolling", "snapcompact"},
		Strategy:   "snapcompact",
	})
	if len(options) != 4 {
		t.Fatalf("options: %+v", options)
	}
	model := options[0]
	if model.ID != idModel || model.Category != categoryModel || model.Type != selectType || model.Current != "fixture/model" {
		t.Fatalf("model option: %+v", model)
	}
	if !equalValues(values(model), []string{"fixture/model", "other/model"}) {
		t.Fatalf("model choices: %+v", values(model))
	}
	effort := options[1]
	if effort.ID != idEffort || effort.Category != categoryThinking || effort.Current != "high" {
		t.Fatalf("effort option: %+v", effort)
	}
	if !equalValues(values(effort), []string{"default", "low", "high"}) {
		t.Fatalf("effort choices: %+v", values(effort))
	}
	context := options[2]
	if context.ID != idWindow || context.Category != categoryModifier || context.Current != "200000" {
		t.Fatalf("window option: %+v", context)
	}
	if !equalValues(values(context), []string{"0", "100000", "200000", "980000"}) {
		t.Fatalf("window choices: %+v", values(context))
	}
	if context.Choices[1].Name != "100k" || context.Choices[3].Name != "1M" {
		t.Fatalf("window labels: %+v", context.Choices)
	}
	strategy := options[3]
	if strategy.ID != idStrategy || strategy.Current != "snapcompact" {
		t.Fatalf("strategy option: %+v", strategy)
	}
	if !equalValues(values(strategy), []string{"auto", "rolling", "snapcompact"}) {
		t.Fatalf("strategy choices: %+v", values(strategy))
	}
}

func TestEffortOptionSurvivesAModelWithoutLevels(t *testing.T) {
	options := configOptions(app.ACPSettings{Model: "fixture/model", Effort: app.EffortInherit})
	if len(options) != 2 || options[0].ID != idEffort {
		t.Fatalf("options: %+v", options)
	}
	effort := options[0]
	if effort.Current != "default" || !equalValues(values(effort), []string{"default"}) {
		t.Fatalf("effort option: %+v", effort)
	}
	if _, offered := (windowOption{}).offer(app.ACPSettings{Model: "fixture/model"}); offered {
		t.Fatal("a model without windows offered a context window")
	}
}

func TestAutomaticWindowIsItsOwnChoice(t *testing.T) {
	models := app.ACPSettings{
		Model:   "fixture/model",
		Windows: map[string][]int{"fixture/model": {100000, 200000}},
		Effort:  app.EffortInherit,
	}
	window := optionByID(configOptions(models), idWindow)
	if window.Current != "0" || !equalValues(values(window), []string{"0", "100000", "200000"}) {
		t.Fatalf("automatic window: %+v", window)
	}
	if !window.offered("0") || window.offered("300000") {
		t.Fatalf("window choices disagreed with validation: %+v", window)
	}
	effort := optionByID(configOptions(models), idEffort)
	if !effort.offered("high") && effort.offered("ultra") {
		t.Fatalf("effort choices disagreed with validation: %+v", effort)
	}
	models.Efforts = map[string][]string{"fixture/model": {"low", "high"}}
	effort = optionByID(configOptions(models), idEffort)
	if !effort.offered("high") || effort.offered("ultra") {
		t.Fatalf("effort choices disagreed with validation: %+v", effort)
	}
}

type recordingBackend struct {
	*fakeBackend
	settings app.ACPSettings
	set      chan settingID
	written  []string
}

func (b *recordingBackend) Settings(context.Context, string) (app.ACPSettings, error) {
	return b.settings, nil
}

func (b *recordingBackend) SetModel(_ context.Context, _ string, model string) error {
	b.set <- idModel
	b.written = append(b.written, model)
	b.settings.Model = model
	return nil
}

func (b *recordingBackend) SetEffort(_ context.Context, _ string, effort string) error {
	b.set <- idEffort
	b.written = append(b.written, effort)
	b.settings.Effort = effort
	return nil
}

func (b *recordingBackend) SetContextWindow(_ context.Context, _ string, tokens *int) error {
	b.set <- idWindow
	if tokens == nil {
		b.written = append(b.written, "automatic")
		b.settings.Window = nil
		return nil
	}
	b.written = append(b.written, strconv.Itoa(*tokens))
	window := *tokens
	b.settings.Window = &window
	return nil
}

func (b *recordingBackend) SetCompactionStrategy(_ context.Context, _ string, strategy *string) error {
	b.set <- idStrategy
	value := ""
	if strategy != nil {
		value = *strategy
	}
	b.written = append(b.written, "strategy:"+value)
	b.settings.Strategy = value
	return nil
}

func configureRequest(id, setting, value string) request {
	params, _ := json.Marshal(map[string]string{"sessionId": "session", "configId": setting, "value": value})
	return request{ID: json.RawMessage(id), Params: params}
}

func configuredSession(t *testing.T, settings app.ACPSettings) (*session, *recordingBackend) {
	t.Helper()
	s, backend := testSession(t)
	recorder := &recordingBackend{fakeBackend: backend, settings: settings, set: make(chan settingID, 4)}
	s.adapter.backend = recorder
	s.adapter.sessions = map[string]*session{s.id: s}
	s.settings = settings
	return s, recorder
}

func TestAModelChangeKeepsTheSavedWindow(t *testing.T) {
	window := 200000
	s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a", "b/b"},
		Model:   "a/a",
		Efforts: map[string][]string{},
		Windows: map[string][]int{},
		Window:  &window,
	})
	s.adapter.setConfigOption(configureRequest("1", "model", "b/b"))
	<-backend.set
	<-s.adapter.writer.flush()
	if s.settings.Window == nil || *s.settings.Window != window {
		t.Fatalf("saved window lost on model switch: %+v", s.settings.Window)
	}
	if s.settings.Model != "b/b" {
		t.Fatalf("model was not adopted: %+v", s.settings)
	}
}

func TestAWindowChangeInvalidatesTheCachedUsageWindow(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{},
		Windows: map[string][]int{"a/a": {100000, 200000}},
		Effort:  app.EffortInherit,
	})
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 100000
	s.adapter.setConfigOption(configureRequest("2", "contextWindow", "200000"))
	<-backend.set
	<-s.adapter.writer.flush()
	if s.usage.window.phase != windowUnknown {
		t.Fatalf("cached usage window survived a window change: %+v", s.usage.window)
	}
	if s.settings.Window == nil || *s.settings.Window != 200000 {
		t.Fatalf("window was not adopted: %+v", s.settings.Window)
	}
}

func TestSelectingAutomaticStrategyClearsTheSessionChoice(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{
		Models:     []string{"a/a"},
		Model:      "a/a",
		Efforts:    map[string][]string{},
		Windows:    map[string][]int{},
		Strategies: []string{"rolling"},
		Strategy:   "rolling",
	})
	s.adapter.setConfigOption(configureRequest("3", "compactionStrategy", "auto"))
	<-backend.set
	<-s.adapter.writer.flush()
	if len(backend.written) != 1 || backend.written[0] != "strategy:" {
		t.Fatalf("automatic strategy did not clear the choice: %v", backend.written)
	}
	if s.settings.Strategy != "" {
		t.Fatalf("strategy was not adopted: %+v", s.settings.Strategy)
	}
	strategy := optionByID(configOptions(s.settings), idStrategy)
	if strategy.Current != "auto" {
		t.Fatalf("reported strategy: %+v", strategy)
	}
}

func TestSelectingTheCurrentValueWritesNothing(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low"}},
		Windows: map[string][]int{},
		Effort:  "low",
	})
	s.adapter.setConfigOption(configureRequest("4", "effort", "low"))
	<-s.adapter.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("a no-op choice wrote %v", backend.written)
	}
}

func TestRefusedChoices(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low"}},
		Windows: map[string][]int{"a/a": {100000}},
		Effort:  app.EffortInherit,
	})
	s.adapter.setConfigOption(configureRequest("5", "unknownOption", "x"))
	s.adapter.setConfigOption(configureRequest("6", "model", "b/b"))
	s.adapter.setConfigOption(configureRequest("7", "contextWindow", "300000"))
	<-s.adapter.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("a refused choice wrote %v", backend.written)
	}
	if s.settings.Model != "a/a" {
		t.Fatalf("a refused model change was adopted: %+v", s.settings)
	}
}

type blockingConfigBackend struct {
	*recordingBackend
	entered chan struct{}
	release chan struct{}
}

func (b *blockingConfigBackend) SetModel(context.Context, string, string) error {
	b.entered <- struct{}{}
	<-b.release
	return nil
}

func TestAConfigChangeKeepsUncertainObservation(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{Models: []string{"a/a", "b/b"}, Model: "a/a", Efforts: map[string][]string{}, Windows: map[string][]int{}})
	blocking := &blockingConfigBackend{recordingBackend: backend, entered: make(chan struct{}, 1), release: make(chan struct{})}
	s.adapter.backend = blocking
	done := make(chan struct{})
	go func() {
		s.adapter.setConfigOption(configureRequest("8", "model", "b/b"))
		close(done)
	}()
	<-blocking.entered
	s.mu.Lock()
	s.fail("Session stream ended")
	s.mu.Unlock()
	close(blocking.release)
	<-done
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost {
		t.Fatalf("config change erased uncertain observation: %v", s.observation)
	}
	if s.settings.Model == "b/b" {
		t.Fatal("config change applied a model after observation was lost")
	}
}

type uncertainWriteBackend struct {
	*recordingBackend
}

func (b *uncertainWriteBackend) SetModel(context.Context, string, string) error {
	return &daemon.UncertainOutcomeError{}
}

func TestAnUncertainConfigWriteRequiresResume(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{Models: []string{"a/a", "b/b"}, Model: "a/a", Efforts: map[string][]string{}, Windows: map[string][]int{}})
	s.adapter.backend = &uncertainWriteBackend{recordingBackend: backend}
	s.adapter.setConfigOption(configureRequest("9", "model", "b/b"))
	<-s.adapter.writer.flush()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != lost {
		t.Fatalf("an uncertain write kept observing: %v", s.observation)
	}
	if s.settings.Model != "a/a" {
		t.Fatalf("an uncertain write was adopted: %+v", s.settings)
	}
}

func TestSelectingAutomaticClearsTheSavedWindow(t *testing.T) {
	window := 120000
	s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{},
		Windows: map[string][]int{"a/a": {100000, 200000}},
		Window:  &window,
	})
	before := optionByID(configOptions(s.settings), idWindow)
	if before.Current != "120000" || !equalValues(values(before), []string{"0", "100000", "200000", "120000"}) {
		t.Fatalf("a saved window cannot be cleared: %+v", before)
	}
	s.adapter.setConfigOption(configureRequest("12", "contextWindow", "0"))
	<-backend.set
	<-s.adapter.writer.flush()
	if len(backend.written) != 1 || backend.written[0] != "automatic" {
		t.Fatalf("automatic did not clear the window: %v", backend.written)
	}
	if s.settings.Window != nil {
		t.Fatalf("cleared window still saved: %+v", s.settings.Window)
	}
	after := optionByID(configOptions(s.settings), idWindow)
	if after.Current != "0" || !equalValues(values(after), []string{"0", "100000", "200000"}) {
		t.Fatalf("window after clearing: %+v", after)
	}
}

func TestNoSavedEffortReadsAsTheModelDefault(t *testing.T) {
	s, backend := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low", "high"}},
		Windows: map[string][]int{},
	})
	offered := optionByID(configOptions(s.settings), idEffort)
	if offered.Current != "default" || !equalValues(values(offered), []string{"default", "low", "high"}) {
		t.Fatalf("effort without a saved level: %+v", offered)
	}
	if offered.offered(app.EffortInherit) {
		t.Fatalf("a session scoped selector still offers inherit: %+v", offered)
	}
	s.adapter.setConfigOption(configureRequest("13", "effort", "default"))
	<-s.adapter.writer.flush()
	if len(backend.written) != 0 {
		t.Fatalf("choosing the shown default wrote %v", backend.written)
	}
}

func TestAStoredInheritReadsAsTheModelDefault(t *testing.T) {
	s, _ := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "a/a",
		Efforts: map[string][]string{"a/a": {"low"}},
		Windows: map[string][]int{},
		Effort:  app.EffortInherit,
	})
	offered := optionByID(configOptions(s.settings), idEffort)
	if offered.Current != "default" || offered.offered(app.EffortInherit) {
		t.Fatalf("a stored inherit: %+v", offered)
	}
	if !offered.offered("default") || !offered.offered("low") {
		t.Fatalf("levels lost: %+v", offered)
	}
}

func TestACatalogueWithoutTheSessionModelKeepsTheModelSelected(t *testing.T) {
	s, _ := configuredSession(t, app.ACPSettings{
		Models:  []string{"a/a"},
		Model:   "gone/model",
		Efforts: map[string][]string{},
		Windows: map[string][]int{},
	})
	model := optionByID(configOptions(s.settings), idModel)
	if model.Current != "gone/model" || !model.offered("gone/model") {
		t.Fatalf("a model no catalogue lists is not selectable: %+v", model)
	}
}
