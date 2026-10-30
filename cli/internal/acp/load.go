package acp

import (
	"encoding/json"

	"albedo/cli/internal/daemon"
)

// consumeLocked routes live events into the bounded observation buffer during
// history replay or attachment validation. The caller holds the session lock.
func (s *session) consumeLocked(event daemon.StreamEvent) error {
	if !s.buffering {
		s.observe(event)
		return nil
	}
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	if event.Type == daemon.EventReset {
		s.failBufferingLocked(problem(-32603, "observation_uncertain", "Session stream reset during load"))
		return s.bufferFailure
	}
	encoded, err := json.Marshal(event)
	if err != nil {
		s.failBufferingLocked(err)
		return err
	}
	if s.bufferedBytes+len(encoded)+1 > maxUnsent {
		s.failBufferingLocked(problem(-32603, "load_buffer_overflow", "Live events exceeded 4 MiB during load"))
		return s.bufferFailure
	}
	s.bufferedBytes += len(encoded) + 1
	s.buffered = append(s.buffered, event)
	return nil
}

func (s *session) failBufferingLocked(err error) {
	if s.bufferFailure == nil {
		s.bufferFailure = err
	}
	if s.replayCancel != nil {
		s.replayCancel()
	}
}

// Drain the writer within each page because one hydrated page can exceed its
// queue limit. Live events continue to buffer while replay waits.

func (s *session) pauseObservation() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.buffering = true
}

func (s *session) resumeObservation() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.drainBufferedLocked(); err != nil {
		s.lose("observation_uncertain", err.Error())
	}
}

func (s *session) drainBufferedLocked() error {
	s.buffering = false
	defer func() {
		s.buffered = nil
		s.bufferedBytes = 0
	}()
	if s.bufferFailure != nil {
		return s.bufferFailure
	}
	for _, event := range s.buffered {
		s.observe(event)
	}
	return nil
}
