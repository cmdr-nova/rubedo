package qr

import (
	"reflect"
	"strings"
	"testing"

	"albedo/cli/internal/property"

	"pgregory.net/rapid"
)

func TestEncodeSizes(t *testing.T) {
	for _, tc := range []struct {
		length, size int
	}{{1, 21}, {17, 21}, {18, 25}, {106, 37}, {271, 57}, {272, 61}, {520, 77}} {
		code, err := Encode(strings.Repeat("a", tc.length))
		if err != nil {
			t.Fatal(err)
		}
		if len(code) != tc.size {
			t.Errorf("%d bytes: size %d, want %d", tc.length, len(code), tc.size)
		}
	}
	if _, err := Encode(strings.Repeat("a", 521)); err == nil {
		t.Error("521 bytes fit, want an error")
	}
}

func TestEncodeStructuralInvariants(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		raw := rapid.SliceOfN(rapid.Byte(), 0, 520).Draw(t, "bytes")
		code, err := Encode(string(raw))
		if err != nil {
			t.Fatalf("Encode(%d bytes) failed: %v", len(raw), err)
		}
		n := len(code)
		if n < 21 || n%2 == 0 || (n-17)%4 != 0 {
			t.Fatalf("invalid QR dimension %d", n)
		}
		dark := 0
		for y, row := range code {
			if len(row) != n {
				t.Fatalf("row %d length %d, want %d", y, len(row), n)
			}
			for _, cell := range row {
				if cell {
					dark++
				}
			}
		}
		if dark == 0 || dark == n*n {
			t.Fatalf("degenerate symbol: %d/%d dark modules", dark, n*n)
		}

		// Three 7x7 finder patterns and their 1-module white separators.
		for _, origin := range [][2]int{{0, 0}, {n - 7, 0}, {0, n - 7}} {
			ox, oy := origin[0], origin[1]
			for dy := -1; dy <= 7; dy++ {
				for dx := -1; dx <= 7; dx++ {
					x, y := ox+dx, oy+dy
					if x < 0 || y < 0 || x >= n || y >= n {
						continue
					}
					dist := max(abs(dx-3), abs(dy-3))
					want := dist != 2 && dist != 4
					if code[y][x] != want {
						t.Fatalf("finder module at (%d,%d) = %v, want %v (origin %v)", x, y, code[y][x], want, origin)
					}
				}
			}
		}

		// Alternating timing patterns between finder separators.
		for i := 8; i <= n-9; i++ {
			want := i%2 == 0
			if code[6][i] != want {
				t.Fatalf("horizontal timing (%d,6) = %v, want %v", i, code[6][i], want)
			}
			if code[i][6] != want {
				t.Fatalf("vertical timing (6,%d) = %v, want %v", i, code[i][6], want)
			}
		}

		// Fixed dark module beside bottom-left format strip.
		if !code[n-8][8] {
			t.Fatalf("fixed dark module at (8,%d) is light", n-8)
		}
	})

	a, err := Encode("hi")
	if err != nil {
		t.Fatal(err)
	}
	b, err := Encode("hello")
	if err != nil {
		t.Fatal(err)
	}
	if reflect.DeepEqual(a, b) {
		t.Fatal("distinct inputs encoded identically")
	}
}

func abs(n int) int {
	if n < 0 {
		return -n
	}
	return n
}

func TestRenderPairsRowsIntoHalfBlocks(t *testing.T) {
	code := Code{{true, false}, {false, true}}
	got := code.Render()
	if !strings.Contains(got, "\x1b[30;47m  ▀▄  \x1b[0m\n") {
		t.Errorf("render = %q", got)
	}
	if lines := strings.Count(got, "\n"); lines != 3 {
		t.Errorf("%d lines, want 3", lines)
	}
}
