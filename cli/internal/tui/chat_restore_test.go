package tui

import (
	"testing"

	"albedo/cli/internal/daemon"
)

// Catches a stop that drops the queued messages the daemon cancelled: they
// must come back after what is typed, with their attachments renumbered
// behind the ones already in the composer, a clip's marker naming its kind.
func TestCancelledQueuedMessagesReturnToTheComposer(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "s"})
	image := daemon.ImageAttachment{ImageMetadata: daemon.ImageMetadata{MimeType: "image/png"}}
	clip := daemon.ImageAttachment{ImageMetadata: daemon.ImageMetadata{MimeType: "audio/mpeg"}}
	m.TextArea.SetValue("draft " + m.Images.add(pastedImage{ImageAttachment: image}))
	m.pendingUsers = []PendingUserTurn{
		{OperationID: "a", Text: "first [Image #1] [Audio #2]", Images: []daemon.ImageAttachment{image, clip}},
		{OperationID: "kept", Text: "not cancelled"},
		{OperationID: "b", Text: "second"},
	}

	m.restoreCancelled([]string{"a", "b"})

	if got, want := m.TextArea.Value(), "draft [Image #1]\n\nfirst [Image #2] [Audio #3]\n\nsecond"; got != want {
		t.Fatalf("composer = %q, want %q", got, want)
	}
	if _, items := m.Images.resolve(m.TextArea.Value()); len(items) != 3 {
		t.Fatalf("composer holds %d images, want 3", len(items))
	}
	if len(m.pendingUsers) != 1 || m.pendingUsers[0].OperationID != "kept" {
		t.Fatalf("pending = %+v, want only the message that was not cancelled", m.pendingUsers)
	}
}
