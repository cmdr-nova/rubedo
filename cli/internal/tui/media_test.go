package tui

import (
	"os"
	"path/filepath"
	"testing"
)

// clipType has to name these clips the way albedo_image does
func TestClipTypeNamesFixturesAsTheDaemonDoes(t *testing.T) {
	dir := filepath.Join("..", "..", "..", "packages", "albedo_image", "test", "fixtures", "clips")
	want := map[string]string{
		"adts.aac":   "audio/aac",
		"audio.m4a":  "audio/mp4",
		"cbr.mp3":    "audio/mpeg",
		"vbr.mp3":    "audio/mpeg",
		"flac.flac":  "audio/flac",
		"opus.ogg":   "audio/ogg",
		"video.mp4":  "video/mp4",
		"video.webm": "video/webm",
		"wav.wav":    "audio/wav",
	}
	for name, mime := range want {
		//nolint:gosec // G304: reads static clip fixtures from the repository tree.
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		if got := clipType(data); got != mime {
			t.Errorf("%s: got %q, want %q", name, got, mime)
		}
	}
	if got := clipType([]byte("\x89PNG\r\n\x1a\n")); got != "" {
		t.Errorf("a PNG reads as clip %q", got)
	}
}
