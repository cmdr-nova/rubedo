package qr

import (
	"strings"
	"testing"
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

// The rows are what OpenCV's QR decoder read back as "hi", so a change to
// the error correction, masking or format bits shows up here.
func TestEncodeMatchesADecodedSymbol(t *testing.T) {
	want := []string{
		"111111100100101111111",
		"100000101001001000001",
		"101110100100001011101",
		"101110101001001011101",
		"101110100011101011101",
		"100000101110101000001",
		"111111101010101111111",
		"000000000011100000000",
		"111110111100110101010",
		"101001000010100100001",
		"010001110011010011110",
		"111101010000000110100",
		"101011100101010010101",
		"000000001011111001001",
		"111111101000101100010",
		"100000100111111001001",
		"101110101010100100100",
		"101110101100100100100",
		"101110101001010011100",
		"100000101100000110100",
		"111111101111010011110",
	}
	code, err := Encode("hi")
	if err != nil {
		t.Fatal(err)
	}
	for y, row := range code {
		var got strings.Builder
		for _, dark := range row {
			if dark {
				got.WriteByte('1')
			} else {
				got.WriteByte('0')
			}
		}
		if got.String() != want[y] {
			t.Errorf("row %d: %s, want %s", y, got.String(), want[y])
		}
	}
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
