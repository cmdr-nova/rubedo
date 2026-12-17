package qr

import (
	"strings"
	"testing"

	"albedo/cli/internal/testutil/property"

	"pgregory.net/rapid"
	rscqr "rsc.io/qr"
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

func TestEncodePreservesSymbolModules(t *testing.T) {
	property.Check(t, func(t *rapid.T) {
		raw := rapid.SliceOfN(rapid.Byte(), 0, 520).Draw(t, "bytes")
		text := string(raw)
		symbol, err := rscqr.Encode(text, rscqr.L)
		if err != nil {
			t.Fatal(err)
		}
		code, err := Encode(text)
		if err != nil {
			t.Fatal(err)
		}
		if len(code) != symbol.Size {
			t.Fatalf("height %d, want %d", len(code), symbol.Size)
		}
		for y, row := range code {
			if len(row) != symbol.Size {
				t.Fatalf("row %d has width %d, want %d", y, len(row), symbol.Size)
			}
			for x, dark := range row {
				if dark != symbol.Black(x, y) {
					t.Fatalf("module at (%d, %d) has wrong polarity", x, y)
				}
			}
		}
	})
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
