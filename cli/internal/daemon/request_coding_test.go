package daemon

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"

	"albedo/cli/internal/testutil/property"
	"albedo/cli/internal/testutil/testwire"

	"github.com/klauspost/compress/zstd"
	"pgregory.net/rapid"
)

// A large request body crosses zstd-coded only to a daemon that advertises
// zstd_requests, and decodes to the request it would have sent uncoded; a
// small one, or one to a daemon without the capability, crosses as identity.
func TestLargeRequestBodiesAreCodedOnlyWhenAdvertised(t *testing.T) {
	type seen struct {
		coding string
		text   string
	}
	for _, advertised := range []bool{false, true} {
		var mu sync.Mutex
		var last seen
		server := testwire.NewDaemon(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/server" {
				var resource map[string]any
				_ = json.Unmarshal([]byte(testwire.Server), &resource)
				if advertised {
					resource["capabilities"].(map[string]any)["zstd_requests"] = 1
				}
				_ = json.NewEncoder(w).Encode(resource)
				return
			}
			var body io.Reader = r.Body
			coding := r.Header.Get("Content-Encoding")
			if coding == "zstd" {
				decoder, err := zstd.NewReader(r.Body)
				if err != nil {
					t.Error(err)
					return
				}
				defer decoder.Close()
				body = decoder
			}
			var request struct {
				Text string `json:"text"`
			}
			if err := json.NewDecoder(body).Decode(&request); err != nil {
				t.Errorf("request body: %v", err)
			}
			mu.Lock()
			last = seen{coding: coding, text: request.Text}
			mu.Unlock()
			id := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
			w.WriteHeader(http.StatusAccepted)
			_ = json.NewEncoder(w).Encode(canonicalInput("s", id, "message", "pending"))
		}))
		conn := attachFake(t, server)
		property.Check(t, func(r *rapid.T) {
			large := rapid.Bool().Draw(r, "large")
			size := rapid.IntRange(1, 8<<10).Draw(r, "small size")
			if large {
				size = rapid.IntRange(24<<10, 64<<10).Draw(r, "large size")
			}
			unit := rapid.SampledFrom([]string{"a", "é", "line\n", "\"quoted\" "}).Draw(r, "unit")
			prompt := strings.Repeat(unit, size/len(unit)+1)
			if _, err := Submit(t.Context(), conn, "s", SubmissionRequest{Content: &prompt}); err != nil {
				r.Fatal(err)
			}
			mu.Lock()
			defer mu.Unlock()
			if want := large && advertised; (last.coding == "zstd") != want || (!want && last.coding != "") {
				r.Fatalf("advertised=%v large=%v crossed as %q", advertised, large, last.coding)
			}
			if last.text != prompt {
				r.Fatal("the coded body did not decode to the prompt")
			}
		})
	}
}
