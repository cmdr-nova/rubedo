package agents

import (
	"errors"
	"testing"
)

func TestReopenKeepsDraftAndResolvesOnlyRetainedOperations(t *testing.T) {
	m := New(nil, "root")
	m.Init()
	m.input.SetValue("unfinished draft")
	m.sendCmd("child", "sent before leaving")
	if len(m.pendingOperations) != 1 {
		t.Fatal("missing pending send")
	}
	streamGen, viewGen := m.Gen, m.viewGen
	m.Reopen(nil, "root")
	m.Init()
	if m.input.Value() != "unfinished draft" || len(m.pendingOperations) != 1 {
		t.Fatal("reopening dropped the draft or pending send")
	}
	m, _ = m.Update(agentsSnapshotMsg{Gen: streamGen, Err: errors.New("obsolete snapshot")})
	m, _ = m.Update(OperationResultMsg{Gen: viewGen, Notice: "obsolete action"})
	if m.err != nil || m.notice != "" {
		t.Fatalf("reopened view accepted stale messages: %v, %q", m.err, m.notice)
	}
	for _, pending := range m.pendingOperations {
		m, _ = m.Update(OperationResultMsg{Gen: viewGen, Handle: pending.Handle, Notice: "sent"})
	}
	if len(m.pendingOperations) != 0 || m.notice != "sent" || m.input.Value() != "unfinished draft" {
		t.Fatal("late send result did not reconcile with the reopened view")
	}
}
