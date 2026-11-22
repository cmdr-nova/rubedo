package acp

import (
	"encoding/json"
	"errors"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

func (s *session) configure(id json.RawMessage, setting settingID, value string) bool {
	s.mu.Lock()
	if s.observation == disconnected {
		s.mu.Unlock()
		return false
	}
	selector, refusal := s.acceptConfig(setting, value)
	s.mu.Unlock()
	switch {
	case refusal != nil:
		s.adapter.respond(id, nil, refusal)
		return true
	case selector == nil:
		s.adapter.respond(id, s.configResult(s.options()), nil)
		return true
	}
	writeErr := selector.write(s.ctx, s.adapter.backend, s.id, value)
	var refreshed app.ACPSettings
	var refreshErr error
	if writeErr == nil {
		refreshed, refreshErr = s.adapter.backend.Settings(s.ctx, s.id)
	}
	options, failure := s.finishConfig(selector, value, writeErr, refreshed, refreshErr)
	if failure != nil {
		s.adapter.respond(id, nil, failure)
		return true
	}
	s.adapter.respond(id, s.configResult(options), nil)
	return true
}

func (s *session) acceptConfig(setting settingID, value string) (setting, *rpcError) {
	selector, known := settingFor(setting)
	if !known {
		return nil, invalidParams("Unknown config option")
	}
	if s.ctx.Err() != nil {
		return nil, uncertain(resumeForConfig)
	}
	if refusal := s.configRefusal(); refusal != nil {
		return nil, refusal
	}
	current, offered := selector.offer(s.settings)
	if !offered || !current.offered(value) {
		return nil, invalidParams("Choose an offered value")
	}
	if value == current.Current {
		return nil, nil
	}
	s.beginConfig()
	return selector, nil
}

func (s *session) finishConfig(selector setting, value string, writeErr error, refreshed app.ACPSettings, refreshErr error) ([]option, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.runEffects(s.endConfig(s.ctx.Err() != nil))
	if s.observation == lost {
		return nil, uncertain(resumeForConfig)
	}
	if writeErr != nil {
		if _, ambiguous := errors.AsType[*daemon.UncertainOutcomeError](writeErr); ambiguous {
			s.runEffects(s.markLost("observation_uncertain", "Session configuration may have changed; resume the session"))
		}
		return nil, writeErr
	}
	if refreshErr == nil {
		s.settings = refreshed
	} else {
		// Keep every selector readable: apply the one value that was written
		// and say that the catalogue behind it could not be re-read.
		s.settings = selector.applied(s.settings, value)
		s.adapter.note("session %s: kept the previous selectors after %s: %v", s.id, selector.id(), refreshErr)
	}
	if selector.invalidatesWindow() {
		s.usage.invalidate()
	}
	options := configOptions(s.settings)
	s.update(configChanged(options))
	return options, nil
}

func (s *session) options() []option {
	s.mu.Lock()
	defer s.mu.Unlock()
	return configOptions(s.settings)
}

func (a *adapter) setConfigOption(message request) {
	var params struct {
		SessionID string          `json:"sessionId"`
		Config    string          `json:"configId"`
		Type      string          `json:"type"`
		Value     json.RawMessage `json:"value"`
	}
	var value string
	if decodeParams(message.Params, &params) != nil || (a.v2 && params.Type != "id") || json.Unmarshal(params.Value, &value) != nil || value == "" {
		a.respond(message.ID, nil, invalidParams("A config id and a string value are required"))
		return
	}
	current := a.attached(params.SessionID)
	if current == nil {
		a.respond(message.ID, nil, noSession(params.SessionID))
		return
	}
	if current.configure(message.ID, settingID(params.Config), value) {
		return
	}
	current, err := a.forInput(params.SessionID)
	if err != nil {
		a.respond(message.ID, nil, err)
		return
	}
	if !current.configure(message.ID, settingID(params.Config), value) {
		a.respond(message.ID, nil, uncertain("The session disconnected again; retry this configuration change"))
	}
}
