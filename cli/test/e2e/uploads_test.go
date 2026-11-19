//go:build unix

package e2e

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"

	"albedo/cli/internal/daemon"
)

type requestLog struct {
	upstream http.RoundTripper
	puts     []string
	bodies   [][]byte
	types    []string
	mu       sync.Mutex
}

func (log *requestLog) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Method == http.MethodPut && req.Body != nil {
		body, err := io.ReadAll(req.Body)
		if err != nil {
			return nil, err
		}
		req.Body = io.NopCloser(bytes.NewReader(body))
		log.mu.Lock()
		log.puts = append(log.puts, req.URL.Path)
		log.bodies = append(log.bodies, body)
		log.types = append(log.types, req.Header.Get("Content-Type"))
		log.mu.Unlock()
	}
	return log.upstream.RoundTrip(req)
}

func TestMessageImagesTravelAsUploads(t *testing.T) {
	profile := providerRoute(t, echoReply)
	t.Parallel()
	attached, err := daemon.Attach(t.Context(), conn(t).Snapshot(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(attached.HTTPClient().CloseIdleConnections)
	log := &requestLog{upstream: attached.HTTPClient().Transport}
	attached.HTTPClient().Transport = log

	id := newSession(t, t.TempDir())
	client := daemon.NewChatClient(attached, id)
	png := "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
	picture := daemon.ImageAttachment{Data: png, ImageMetadata: daemon.ImageMetadata{MimeType: daemon.ImagePNG, Width: 1, Height: 1, Bytes: 69}}
	handle, err := client.PrepareTurn("look at this", []daemon.ImageAttachment{picture}, nil, false)
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if result, sendErr := client.SubmitOperation(context.Background(), handle); sendErr != nil || result.OperationID != handle.ID() {
			t.Fatalf("send: %+v %v", result, sendErr)
		}
	}
	waitIdle(t, id, profile, 1)

	log.mu.Lock()
	puts, bodies, types := log.puts, log.bodies, log.types
	log.mu.Unlock()
	if len(puts) != 4 || !strings.Contains(puts[0], "/uploads/") || puts[2] != puts[0] || !strings.Contains(puts[1], "/inputs/") {
		t.Fatalf("requests: %q", puts)
	}
	want, _ := base64.StdEncoding.DecodeString(png)
	if !bytes.Equal(bodies[0], want) || types[0] != "image/png" {
		t.Fatalf("the upload sent %q as %q", bodies[0], types[0])
	}
	var input struct{ Images []map[string]string }
	if err = json.Unmarshal(bodies[1], &input); err != nil {
		t.Fatal(err)
	}
	if len(input.Images) != 1 || !strings.HasSuffix(puts[0], "/"+input.Images[0]["upload"]) {
		t.Fatalf("the message names %v", input.Images)
	}
	requests := suite.provider.requests(profile)
	if len(requests) != 1 {
		t.Fatalf("the resend reached the model: %d requests", len(requests))
	}
	if forwarded, _ := json.Marshal(requests[0]); !bytes.Contains(forwarded, []byte(png)) {
		t.Fatal("the model did not get the picture")
	}

	// the model reads no audio, so the clip goes up and then the message is refused
	_, err = client.Send(context.Background(), "listen", []daemon.ImageAttachment{silentWAV()})
	if api, ok := err.(*daemon.APIError); !ok || api.Code != "image_rejected" {
		t.Fatalf("a clip to a model that reads no audio: %v", err)
	}
	log.mu.Lock()
	defer log.mu.Unlock()
	if last := log.types[len(log.types)-2]; last != "audio/wav" {
		t.Fatalf("the clip went up as %q", last)
	}
}

func silentWAV() daemon.ImageAttachment {
	samples := make([]byte, 16000)
	var wav bytes.Buffer
	wav.WriteString("RIFF")
	_ = binary.Write(&wav, binary.LittleEndian, uint32(36+len(samples)))
	wav.WriteString("WAVEfmt ")
	for _, field := range []any{uint32(16), uint16(1), uint16(1), uint32(8000), uint32(16000), uint16(2), uint16(16)} {
		_ = binary.Write(&wav, binary.LittleEndian, field)
	}
	wav.WriteString("data")
	_ = binary.Write(&wav, binary.LittleEndian, uint32(len(samples)))
	wav.Write(samples)
	return daemon.ImageAttachment{
		Data:          base64.StdEncoding.EncodeToString(wav.Bytes()),
		ImageMetadata: daemon.ImageMetadata{MimeType: "audio/wav", Bytes: wav.Len()},
	}
}
