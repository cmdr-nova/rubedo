// Package acp model-option tests cover the option/choice agreement that a
// scripted E2E provider does not expose through its empty model catalogue.
package acp

import (
	"context"
	"encoding/json"
	"testing"

	"albedo/cli/internal/app"
)

type blockingModelBackend struct {
	*fakeBackend
	entered chan struct{}
	release chan struct{}
}

func (b *blockingModelBackend) SetModel(_ context.Context, _ string, model string) (app.ACPModels, error) {
	b.entered <- struct{}{}
	<-b.release
	return app.ACPModels{Current: model}, nil
}

type windowBackend struct{ *fakeBackend }

func (b *windowBackend) SetContextWindow(_ context.Context, _ string, tokens int) (app.ACPModels, error) {
	window := tokens
	return app.ACPModels{Current: "a/a", CurrentContextWindow: &window}, nil
}

type modelOnlyBackend struct{ *fakeBackend }

func (b *modelOnlyBackend) SetModel(_ context.Context, _ string, model string) (app.ACPModels, error) {
	return app.ACPModels{Current: model}, nil
}

func TestModelSwitchKeepsSavedContextWindow(t *testing.T) {
	s, backend := testSession(t)
	s.adapter.sessions = map[string]*session{s.id: s}
	s.adapter.backend = &modelOnlyBackend{backend}
	window := 200000
	s.models = app.ACPModels{
		Current:              "a/a",
		Available:            []string{"a/a", "b/b"},
		CurrentContextWindow: &window,
	}
	s.adapter.setConfigOption(request{ID: json.RawMessage("4"), Params: json.RawMessage(`{"sessionId":"session","configId":"model","value":"b/b"}`)})
	<-s.adapter.writer.flush()
	if s.models.CurrentContextWindow == nil || *s.models.CurrentContextWindow != window {
		t.Fatalf("saved window lost on model switch: %+v", s.models.CurrentContextWindow)
	}
}

func TestContextWindowChangeInvalidatesCachedWindow(t *testing.T) {
	s, backend := testSession(t)
	s.adapter.sessions = map[string]*session{s.id: s}
	s.adapter.backend = &windowBackend{backend}
	s.models = app.ACPModels{
		Current:        "a/a",
		Available:      []string{"a/a"},
		ContextOptions: map[string][]int{"a/a": {100000, 200000}},
	}
	s.usage.window.phase = windowKnown
	s.usage.window.tokens = 100000
	s.adapter.setConfigOption(request{ID: json.RawMessage("3"), Params: json.RawMessage(`{"sessionId":"session","configId":"contextWindow","value":"200000"}`)})
	<-s.adapter.writer.flush()
	if s.usage.window.phase != windowUnknown {
		t.Fatalf("cached usage window survived a window change: %v", s.usage.window)
	}
}

type effortBackend struct{ *fakeBackend }

func (b *effortBackend) SetEffort(_ context.Context, _ string, effort string) (app.ACPModels, error) {
	return app.ACPModels{CurrentEffort: effort}, nil
}

type strategyBackend struct{ *fakeBackend }

func (b *strategyBackend) SetCompactionStrategy(_ context.Context, _ string, strategy string) (app.ACPModels, error) {
	return app.ACPModels{Strategies: []string{"rolling", "snapcompact"}, CurrentStrategy: strategy}, nil
}

func TestCompactionStrategyChangeUpdatesOptions(t *testing.T) {
	s, backend := testSession(t)
	s.adapter.sessions = map[string]*session{s.id: s}
	s.adapter.backend = &strategyBackend{backend}
	s.models = app.ACPModels{
		Current:         "fixture/model",
		Available:       []string{"fixture/model"},
		Strategies:      []string{"rolling", "snapcompact"},
		CurrentStrategy: "auto",
	}
	s.adapter.setConfigOption(request{ID: json.RawMessage("6"), Params: json.RawMessage(`{"sessionId":"session","configId":"compactionStrategy","value":"rolling"}`)})
	<-s.adapter.writer.flush()
	if s.models.CurrentStrategy != "rolling" || s.models.Current != "fixture/model" {
		t.Fatalf("strategy change: %+v", s.models)
	}
	strategy := modelOptions(s.models)[len(modelOptions(s.models))-1]
	if strategy["currentValue"] != "rolling" {
		t.Fatalf("reported strategy: %v", strategy["currentValue"])
	}
}

func TestEffortChangeKeepsCurrentModel(t *testing.T) {
	s, backend := testSession(t)
	s.adapter.sessions = map[string]*session{s.id: s}
	s.adapter.backend = &effortBackend{backend}
	s.models = app.ACPModels{
		Current:   "github-copilot/gemini-4-hydrogen",
		Available: []string{"github-copilot/gemini-4-hydrogen"},
		Efforts: map[string][]string{
			"github-copilot/gemini-4-hydrogen": {"low", "medium", "high", "xhigh"},
		},
	}
	s.adapter.setConfigOption(request{ID: json.RawMessage("5"), Params: json.RawMessage(`{"sessionId":"session","configId":"effort","value":"medium"}`)})
	<-s.adapter.writer.flush()
	if s.models.Current != "github-copilot/gemini-4-hydrogen" {
		t.Fatalf("current model lost: %q", s.models.Current)
	}
	effort := modelOptions(s.models)[1]
	if effort["currentValue"] != "medium" {
		t.Fatalf("effort current value: %v", effort["currentValue"])
	}
	values := map[string]bool{}
	for _, choice := range effort["options"].([]map[string]string) {
		values[choice["value"]] = true
	}
	if !values["low"] || !values["medium"] || !values["xhigh"] {
		t.Fatalf("effort choices lost: %v", values)
	}
}

func TestConfigChangeKeepsUncertainObservation(t *testing.T) {
	s, backend := testSession(t)
	s.adapter.sessions = map[string]*session{s.id: s}
	b := &blockingModelBackend{fakeBackend: backend, entered: make(chan struct{}, 1), release: make(chan struct{})}
	s.adapter.backend = b
	s.models = app.ACPModels{Current: "a/a", Available: []string{"a/a", "b/b"}}
	done := make(chan struct{})
	go func() {
		s.adapter.setConfigOption(request{ID: json.RawMessage("2"), Params: json.RawMessage(`{"sessionId":"session","configId":"model","value":"b/b"}`)})
		close(done)
	}()
	<-b.entered
	s.mu.Lock()
	s.fail("observation_uncertain", "Session stream ended")
	s.mu.Unlock()
	close(b.release)
	<-done
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.observation != uncertain {
		t.Fatalf("config change erased uncertain observation: %v", s.observation)
	}
	if s.models.Current == "b/b" {
		t.Fatal("config change applied a model after observation was lost")
	}
}

func TestSessionScopedEffortsAreReported(t *testing.T) {
	models := app.ACPModels{
		Current:       "github-copilot/gemini-4-hydrogen",
		CurrentEffort: "inherit",
		Efforts: map[string][]string{
			"github-copilot/gemini-4-hydrogen": {"low", "high"},
		},
	}
	applySessionModel(&models, app.ACPModel{
		ID:      models.Current,
		Efforts: []string{"low", "medium", "high"},
	}, nil)
	options := modelOptions(models)
	var effort map[string]any
	for _, option := range options {
		if option["id"] == "effort" {
			effort = option
		}
	}
	if effort == nil {
		t.Fatalf("no effort option: %v", options)
	}
	values := map[string]bool{}
	for _, choice := range effort["options"].([]map[string]string) {
		values[choice["value"]] = true
	}
	if !values["medium"] || !validConfigValue(models, "effort", "medium") {
		t.Fatalf("session-scoped medium effort was not reported: %v", effort)
	}
}

func TestModelOptionsReportEffortWithoutCatalogChoices(t *testing.T) {
	models := app.ACPModels{Current: "fixture/model", CurrentEffort: "inherit"}
	options := modelOptions(models)
	if len(options) != 2 || options[0]["id"] != "effort" {
		t.Fatalf("options: %v", options)
	}
	effort := options[0]
	if effort["currentValue"] != "inherit" {
		t.Fatalf("effort current value: %v", effort["currentValue"])
	}
	choices := effort["options"].([]map[string]string)
	if len(choices) != 2 || choices[0]["value"] != "inherit" || choices[1]["value"] != "default" {
		t.Fatalf("choices: %v", choices)
	}
}

func TestModelOptionsExposeSessionCompactionStrategies(t *testing.T) {
	models := app.ACPModels{
		Current:         "fixture/model",
		Strategies:      []string{"rolling", "snapcompact"},
		CurrentStrategy: "snapcompact",
	}
	options := modelOptions(models)
	strategy := options[len(options)-1]
	if strategy["id"] != "compactionStrategy" || strategy["currentValue"] != "snapcompact" {
		t.Fatalf("strategy option: %v", strategy)
	}
	values := map[string]bool{}
	for _, choice := range strategy["options"].([]map[string]string) {
		values[choice["value"]] = true
	}
	if !values["auto"] || !values["rolling"] || !values["snapcompact"] {
		t.Fatalf("strategy choices: %v", values)
	}
	if !validConfigValue(models, "compactionStrategy", "rolling") || validConfigValue(models, "compactionStrategy", "other") {
		t.Fatal("strategy validation did not match offered choices")
	}
}

func TestModelOptionsOfferTheAutomaticWindowValue(t *testing.T) {
	models := app.ACPModels{
		Current:        "fixture/model",
		CurrentEffort:  "inherit",
		ContextOptions: map[string][]int{"fixture/model": {100000, 200000}},
	}
	options := modelOptions(models)
	window := options[1]
	if window["id"] != "contextWindow" || window["currentValue"] != "0" {
		t.Fatalf("window option: %v", window)
	}
	values := map[string]bool{}
	for _, choice := range window["options"].([]map[string]string) {
		values[choice["value"]] = true
	}
	if !values["0"] || !values["100000"] {
		t.Fatalf("window choices: %v", values)
	}
	if !validConfigValue(models, "contextWindow", "0") {
		t.Fatal("the reported automatic value must be selectable")
	}
}

func TestModelOptionsIncludeEffortChoices(t *testing.T) {
	models := app.ACPModels{
		Current:        "fixture/model",
		Available:      []string{"fixture/model", "other/model"},
		CurrentEffort:  "high",
		Efforts:        map[string][]string{"fixture/model": {"low", "high"}},
		ContextOptions: map[string][]int{"fixture/model": {100000, 200000}},
	}
	options := modelOptions(models)
	if len(options) != 4 {
		t.Fatalf("options: %v", options)
	}
	effort := options[1]
	if effort["id"] != "effort" || effort["category"] != "thought_level" || effort["currentValue"] != "high" {
		t.Fatalf("effort option: %v", effort)
	}
	choices := effort["options"].([]map[string]string)
	if len(choices) != 4 || choices[0]["value"] != "inherit" || choices[3]["value"] != "high" {
		t.Fatalf("choices: %v", choices)
	}
	if !validConfigValue(models, "effort", "high") || validConfigValue(models, "effort", "ultra") {
		t.Fatal("effort validation did not match the offered choices")
	}
	if !validConfigValue(models, "model", "other/model") || validConfigValue(models, "model", "missing") {
		t.Fatal("model validation did not match the catalogue")
	}
	window := options[2]
	if window["id"] != "contextWindow" || window["currentValue"] != "0" {
		t.Fatalf("context window option: %v", window)
	}
	if !validConfigValue(models, "contextWindow", "200000") || validConfigValue(models, "contextWindow", "300000") {
		t.Fatal("context window validation did not match the catalogue")
	}
}
