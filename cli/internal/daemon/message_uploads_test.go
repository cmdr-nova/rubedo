package daemon

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"

	"albedo/cli/internal/testutil/testwire"
)

// A message's pictures and clips go up first as their own bytes under their
// media type, then the message names each upload. Submitting the prepared
// turn again resends the same uploads and the same input, never new ones.
func TestMessageAttachmentsTravelAsUploadsTheMessageNames(t *testing.T) {
	type put struct {
		path, mediaType string
		body            []byte
	}
	var mu sync.Mutex
	var puts []put
	conn := controlledConnection(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		mu.Lock()
		puts = append(puts, put{r.URL.Path, r.Header.Get("Content-Type"), body})
		mu.Unlock()
		id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		switch {
		case strings.HasPrefix(r.URL.Path, "/sessions/s/uploads/"):
			_ = json.NewEncoder(w).Encode(map[string]any{"id": id, "mime_type": r.Header.Get("Content-Type"), "width": 1, "height": 1, "size": len(body), "expires_at": "2026-10-04T00:00:00Z"})
		case strings.HasPrefix(r.URL.Path, "/sessions/s/inputs/"):
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(canonicalInput("s", id, "message", "pending"))
		default:
			testwire.WriteProblem(w, http.StatusNotFound, "resource_not_found", "unknown route")
		}
	})
	png, _ := base64.StdEncoding.DecodeString("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")
	clip := []byte("RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x00\x00\x00\x00")
	attachments := []ImageAttachment{
		{Data: base64.StdEncoding.EncodeToString(png), MimeType: ImagePNG, Width: 1, Height: 1, Bytes: len(png)},
		{Data: base64.StdEncoding.EncodeToString(clip), MimeType: "audio/wav", Bytes: len(clip)},
	}
	text := "look and listen"
	handle, err := NewSubmission("s", SubmissionRequest{Content: &text, Images: attachments})
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if result, err := SubmitOperation(t.Context(), conn, handle); err != nil || result.OperationID != handle.ID() {
			t.Fatalf("submit: %+v %v", result, err)
		}
	}
	mu.Lock()
	defer mu.Unlock()
	if len(puts) != 6 || !slices.EqualFunc(puts[:3], puts[3:], func(a, b put) bool { return a.path == b.path && bytes.Equal(a.body, b.body) }) {
		t.Fatalf("the resend changed its requests: %+v", puts)
	}
	for index, want := range [][]byte{png, clip} {
		if !strings.HasPrefix(puts[index].path, "/sessions/s/uploads/") || puts[index].mediaType != string(attachments[index].MimeType) || !bytes.Equal(puts[index].body, want) {
			t.Fatalf("upload %d went up as %s %s", index, puts[index].path, puts[index].mediaType)
		}
	}
	var message struct {
		Images []struct {
			Upload string `json:"upload"`
		} `json:"images"`
	}
	if puts[2].path != "/sessions/s/inputs/"+handle.ID() || json.Unmarshal(puts[2].body, &message) != nil || len(message.Images) != 2 {
		t.Fatalf("the message is %s %s", puts[2].path, puts[2].body)
	}
	for index, image := range message.Images {
		if puts[index].path != "/sessions/s/uploads/"+image.Upload {
			t.Fatalf("the message names %s for upload %s", image.Upload, puts[index].path)
		}
	}
}
