package tui

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"image"
	"image/color"
	"image/png"
	"math"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"

	"github.com/charmbracelet/x/ansi"
	"github.com/charmbracelet/x/ansi/kitty"
)

func makeFuzzPNG(w, h int) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := range h {
		for x := range w {
			img.SetNRGBA(x, y, color.NRGBA{R: uint8(x * 17 & 0xff), G: uint8(y * 31 & 0xff), B: 0x80, A: 0xff})
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

func makeFuzzPNGHeader(w, h uint32) []byte {
	var buf bytes.Buffer
	buf.Write([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	_ = binary.Write(&buf, binary.BigEndian, uint32(13))
	buf.WriteString("IHDR")
	_ = binary.Write(&buf, binary.BigEndian, w)
	_ = binary.Write(&buf, binary.BigEndian, h)
	buf.Write([]byte{8, 6, 0, 0, 0})
	_ = binary.Write(&buf, binary.BigEndian, uint32(0))
	return buf.Bytes()
}

// FuzzPictureAndThumbnails fuzzes WebP/PNG/JPEG header parsing, image ceiling
// scaling, Kitty thumbnail transmission, and Unicode placeholder grid building.
func FuzzPictureAndThumbnails(f *testing.F) {
	vp8x, _ := base64.StdEncoding.DecodeString("UklGRhYAAABXRUJQVlA4WAoAAAAAAAAAtwsAEwAA")
	vp8l, _ := base64.StdEncoding.DecodeString("UklGRhIAAABXRUJQVlA4TAYAAAAvAMgDAAA=")
	vp8, _ := base64.StdEncoding.DecodeString("UklGRhYAAABXRUJQVlA4IAoAAAAAAACdASqABzgE")

	f.Add(makeFuzzPNG(4, 3), 4, 3, uint8(16), false)
	f.Add(makeFuzzPNG(300, 100), 300, 100, uint8(255), true)
	f.Add(makeFuzzPNGHeader(0x7fffffff, 0x7fffffff), math.MaxInt, 1, uint8(0), false)
	f.Add(makeFuzzPNGHeader(0, 0), 1, math.MaxInt, uint8(42), true)
	f.Add(vp8x, 3000, 20, uint8(17), false)
	f.Add(vp8l, 2049, 16, uint8(18), false)
	f.Add(vp8, 1920, 1080, uint8(19), false)
	f.Add([]byte("RIFF\x10\x00\x00\x00WEBPVP8 \x00\x00"), 0, 0, uint8(20), false)
	f.Add([]byte("RIFF\xff\xff\xff\xffWEBPVP8X\xff\xff\xff\xff"), -5, -5, uint8(21), true)
	f.Add([]byte("RIFF\x0f\x00\x00\x00WEBPXXXX\x03\x00\x00\x00\x01\x02\x03"), 16384, 16384, uint8(22), false)
	f.Add([]byte{}, 20000, 20000, uint8(23), false)

	f.Fuzz(func(t *testing.T, raw []byte, w, h int, id uint8, wrapped bool) {
		if len(raw) > 64*1024 {
			return
		}

		// 1. webpShape and pictureShape invariants.
		if wp, isWebP, err := webpShape(raw); isWebP && err == nil {
			if wp.format != "webp" || wp.width <= 0 || wp.height <= 0 {
				t.Fatalf("webpShape returned invalid shape: %+v", wp)
			}
		}
		if p, err := pictureShape(raw); err == nil {
			if p.width <= 0 || p.height <= 0 || p.format == "" {
				t.Fatalf("pictureShape returned invalid shape: %+v", p)
			}
			switch p.mime() {
			case daemon.ImagePNG, daemon.ImageJPEG, daemon.ImageWEBP:
			default:
				t.Fatalf("unexpected mime %q", p.mime())
			}
		}

		// 2. fitScale / fittedSize invariants for positive dimensions.
		if w > 0 && h > 0 {
			scale := fitScale(w, h)
			if scale <= 0 || scale > 1 || math.IsNaN(scale) || math.IsInf(scale, 0) {
				t.Fatalf("fitScale(%d, %d) = %v out of (0, 1]", w, h, scale)
			}
			fw, fh := fittedSize(w, h)
			if fw < 1 || fh < 1 || fw > MaxImageEdge || fh > MaxImageEdge || int64(fw)*int64(fh) > MaxImagePixels {
				t.Fatalf("fittedSize(%d, %d) = (%d, %d) violates ceilings", w, h, fw, fh)
			}
		}

		// 3. thumbnailCells must always fit within [1..thumbCols] x [1..thumbRows].
		cols, rows := thumbnailCells(w, h)
		if cols < 1 || cols > thumbCols || rows < 1 || rows > thumbRows {
			t.Fatalf("thumbnailCells(%d, %d) = (%d, %d) out of bounds", w, h, cols, rows)
		}

		// 4. placeholderRows invariants.
		grid := placeholderRows(thumbnail{id: int(id), cols: cols, rows: rows})
		if len(grid) != rows {
			t.Fatalf("placeholderRows returned %d rows, want %d", len(grid), rows)
		}
		for r, line := range grid {
			if gotW := ansi.StringWidth(line); gotW != cols {
				t.Fatalf("placeholder row %d width=%d want %d", r, gotW, cols)
			}
			runes := []rune(ansi.Strip(line))
			if len(runes) != cols*3 {
				t.Fatalf("placeholder row %d rune count=%d want %d", r, len(runes), cols*3)
			}
			for c := range cols {
				if runes[c*3] != kitty.Placeholder || runes[c*3+1] != kitty.Diacritic(r) || runes[c*3+2] != kitty.Diacritic(c) {
					t.Fatalf("placeholder cell (%d,%d) mismatch", r, c)
				}
			}
		}

		// 5. transmitThumbnail on raw bytes (only when decodable by stdlib image
		// with bounded pixel budget so crafted PNG bombs don't OOM during fuzzing).
		if cfg, _, err := image.DecodeConfig(bytes.NewReader(raw)); err == nil &&
			cfg.Width > 0 && cfg.Height > 0 && int64(cfg.Width)*int64(cfg.Height) <= 1_000_000 {
			thumb, seq, ok := transmitThumbnail(
				graphics{supported: true, wrapped: wrapped},
				daemon.ImageAttachment{Data: base64.StdEncoding.EncodeToString(raw)},
			)
			if ok {
				if thumb.id < 16 || thumb.id > 255 {
					t.Fatalf("transmitThumbnail id=%d out of [16,255]", thumb.id)
				}
				if thumb.cols < 1 || thumb.cols > thumbCols || thumb.rows < 1 || thumb.rows > thumbRows {
					t.Fatalf("transmitThumbnail size %dx%d out of bounds", thumb.cols, thumb.rows)
				}
				if seq == "" || !strings.HasSuffix(seq, "\x1b\\") {
					t.Fatalf("transmitThumbnail sequence missing ST terminator")
				}
			}
		}
	})
}
