package clipboard

import (
	"bytes"
	"encoding/hex"
	"strings"
	"testing"
)

// FuzzAppleScriptHex checks strict decoding and round trips.
func FuzzAppleScriptHex(f *testing.F) {
	f.Add("hello world", "sess-1", 120, []byte("«data PNGf89504e47»"))
	f.Add("\x1b]2;injected\x07\x1b[31mred\x1b[0m\x1b_APC\x1b\\\x1bPDCS\x1b\\", "\x1b]0;bad\a", 20, []byte("  «data JPEGffd8ffe0» \n"))
	f.Add("bidi\u202eoverride\u2066zero\u200bwidth\u2028sep\u2029para\x00\x07\x7f\u009b", "id", 10, []byte("«data PNGf»"))
	f.Add("\xff\xfe\x80\xc0\xaf日本語テスト👨‍👩‍👧‍👦", "\xff\xfe", 5, []byte("«data \xff\xfe\x80\x81abcd»"))
	f.Add(strings.Repeat("界", 200), "full-id", 0, []byte("«data PNGf0»"))
	f.Add("   \t\r\n   ", "", -1, []byte("not applescript"))

	f.Fuzz(func(t *testing.T, _, _ string, _ int, appleRaw []byte) {
		if len(appleRaw) > 8*1024 {
			return
		}
		// 3. parseAppleScriptHex invariants and round-trip.
		decoded, err := parseAppleScriptHex(appleRaw)
		if err == nil && len(decoded) == 0 {
			t.Fatalf("parseAppleScriptHex succeeded with empty output for %q", appleRaw)
		}
		if len(appleRaw) > 0 && len(appleRaw) <= 2048 {
			wrapped := []byte("«data PNGf" + hex.EncodeToString(appleRaw) + "»")
			rt, rtErr := parseAppleScriptHex(wrapped)
			if rtErr != nil || !bytes.Equal(rt, appleRaw) {
				t.Fatalf("parseAppleScriptHex round-trip failed: err=%v len=%d want=%d", rtErr, len(rt), len(appleRaw))
			}
		}
	})
}
