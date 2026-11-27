package terminal

import "testing"

// The OSC 7577 specification publishes this signed clear record so producers
// can verify the digest algorithm and exact wire representation.
func TestResumeClearWireVector(t *testing.T) {
	const want = "\x1b]7577;pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\"
	if got := resumeRecord("dummy-token-replace-me", "", 74877, 1795543200); got != want {
		t.Fatalf("clear report = %q, want %q", got, want)
	}
}
