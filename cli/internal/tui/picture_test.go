package tui

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/color"
	"image/png"
	"strings"
	"testing"

	"albedo/cli/internal/daemon"
)

func nextNoiseByte(state *uint64) byte {
	*state += 0x9e3779b97f4a7c15
	z := *state
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return byte((z ^ (z >> 31)) & 0xff)
}

// noised fills a picture with the least compressible pixels, so a test can
// make one that is genuinely over a byte budget.
func noised(width, height int) *image.NRGBA {
	img := image.NewNRGBA(image.Rect(0, 0, width, height))
	state := uint64(7)
	for i := 0; i < len(img.Pix); i += 4 {
		img.Pix[i], img.Pix[i+1], img.Pix[i+2], img.Pix[i+3] = nextNoiseByte(&state), nextNoiseByte(&state), nextNoiseByte(&state), 0xff
	}
	return img
}

func encodedPNG(t *testing.T, img image.Image) []byte {
	t.Helper()
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func attachDecoded(t *testing.T, data []byte) *daemon.ImageAttachment {
	t.Helper()
	attachment, err := clipboardImage(data)
	if err != nil {
		t.Fatal(err)
	}
	return attachment
}

func TestPictureInsideEveryLimitKeepsItsBytes(t *testing.T) {
	data := encodedPNG(t, noised(40, 30))
	attachment := attachDecoded(t, data)
	if attachment.MimeType != daemon.ImagePNG || attachment.Width != 40 || attachment.Height != 30 || attachment.Bytes != len(data) {
		t.Fatalf("attachment = %+v, want the picture as it came", attachment.ImageMetadata)
	}
	sent, err := base64.StdEncoding.DecodeString(attachment.Data)
	if err != nil || !bytes.Equal(sent, data) {
		t.Fatal("a picture inside every limit was re-encoded")
	}
}

func TestPictureOverTheEdgeIsFittedDown(t *testing.T) {
	data := encodedPNG(t, noised(20000, 10))
	attachment := attachDecoded(t, data)
	if attachment.Width != MaxImageEdge || attachment.Height != 8 {
		t.Fatalf("%dx%d, want the aspect kept under a %d edge", attachment.Width, attachment.Height, MaxImageEdge)
	}
	if attachment.Bytes > MaxImageBytes {
		t.Fatalf("%d bytes, over the %d a picture holds", attachment.Bytes, MaxImageBytes)
	}
	if _, format, err := image.DecodeConfig(bytes.NewReader(sentBytes(t, attachment))); err != nil || format != "png" {
		t.Fatalf("fitted picture decodes as %q, %v", format, err)
	}
}

func TestPictureOverTheByteBudgetIsFittedDown(t *testing.T) {
	data := encodedPNG(t, noised(1400, 1400))
	if len(data) <= MaxImageBytes {
		t.Fatalf("fixture is %d bytes, not over the budget", len(data))
	}
	attachment := attachDecoded(t, data)
	if attachment.Bytes > MaxImageBytes {
		t.Fatalf("%d bytes, over the %d a picture holds", attachment.Bytes, MaxImageBytes)
	}
	if attachment.Width != 1400 || attachment.Height != 1400 {
		t.Fatalf("%dx%d, want the picture's own size", attachment.Width, attachment.Height)
	}
	if attachment.MimeType != daemon.ImageJPEG {
		t.Fatalf("%s, want a picture that steps down to jpeg", attachment.MimeType)
	}
	cfg, _, err := image.DecodeConfig(bytes.NewReader(sentBytes(t, attachment)))
	if err != nil || cfg.Width != 1400 || cfg.Height != 1400 {
		t.Fatalf("fitted picture is %dx%d, %v", cfg.Width, cfg.Height, err)
	}
}

// webpShape has to read the same dimensions albedo_image does.
func TestPictureReadsWebpHeaders(t *testing.T) {
	for _, tc := range []struct {
		encoded       string
		width, height int
	}{
		{"UklGRhYAAABXRUJQVlA4WAoAAAAAAAAAtwsAEwAA", 3000, 20},
		{"UklGRhIAAABXRUJQVlA4TAYAAAAvAMgDAAA=", 2049, 16},
		{"UklGRhYAAABXRUJQVlA4IAoAAAAAAACdASqABzgE", 1920, 1080},
	} {
		data, err := base64.StdEncoding.DecodeString(tc.encoded)
		if err != nil {
			t.Fatal(err)
		}
		attachment := attachDecoded(t, data)
		if attachment.MimeType != daemon.ImageWEBP || attachment.Width != tc.width || attachment.Height != tc.height {
			t.Errorf("webp = %s %dx%d, want image/webp %dx%d", attachment.MimeType, attachment.Width, attachment.Height, tc.width, tc.height)
		}
		if sent, _ := base64.StdEncoding.DecodeString(attachment.Data); !bytes.Equal(sent, data) {
			t.Error("a webp inside every limit was re-encoded")
		}
	}
}

// a chunk may end on an odd size, whose pad byte the file does not hold.
func TestPictureReadsAWebpThatEndsOnAnOddChunk(t *testing.T) {
	chunk := append([]byte("XXXX"), 3, 0, 0, 0)
	chunk = append(chunk, 1, 2, 3)
	data := append([]byte("RIFF"), byte((4+len(chunk))&0xff), 0, 0, 0)
	data = append(data, "WEBP"...)
	data = append(data, chunk...)
	if _, err := clipboardImage(data); err == nil || !strings.Contains(err.Error(), "is invalid or incomplete") {
		t.Fatalf("error = %v, want a webp without dimensions named", err)
	}
}

func TestPictureSaysWhenAWebpCannotBeFitted(t *testing.T) {
	// a VP8X header alone: 30000x10, past the edge.
	data, err := base64.StdEncoding.DecodeString("UklGRhYAAABXRUJQVlA4WAoAAAAAAAAAL3UACQAA")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := clipboardImage(data); err == nil || !strings.Contains(err.Error(), "webp cannot be re-encoded") {
		t.Fatalf("error = %v, want a webp it cannot fit named", err)
	}
}

func TestFitScaleBringsAPictureUnderTheCeilings(t *testing.T) {
	for _, tc := range [][2]int{{4000, 3000}, {20000, 4000}, {16384, 16384}, {8000, 8000}} {
		width, height := tc[0], tc[1]
		if scale := fitScale(width, height); scale <= 0 || scale > 1 {
			t.Fatalf("%dx%d scales by %v", width, height, scale)
		}
		fittedWidth, fittedHeight := fittedSize(width, height)
		if fittedWidth > MaxImageEdge || fittedHeight > MaxImageEdge || fittedWidth*fittedHeight > MaxImagePixels {
			t.Errorf("%dx%d fits to %dx%d, over a ceiling", width, height, fittedWidth, fittedHeight)
		}
	}
	if fitScale(100, 100) != 1 {
		t.Error("a small picture was scaled")
	}
}

func TestResampleAveragesTheSourceArea(t *testing.T) {
	src := image.NewNRGBA(image.Rect(0, 0, 4, 4))
	blocks := [4]struct{ r, g, b uint8 }{{0, 0, 0}, {255, 255, 255}, {128, 128, 128}, {200, 30, 90}}
	for y := range 4 {
		for x := range 4 {
			block := blocks[y/2*2+x/2]
			src.SetNRGBA(x, y, color.NRGBA{R: block.r, G: block.g, B: block.b, A: 0xff})
		}
	}
	fitted := resample(src, 2, 2)
	for y := range 2 {
		for x := range 2 {
			block := blocks[y*2+x]
			got := fitted.NRGBAAt(x, y)
			if got.R != block.r || got.G != block.g || got.B != block.b || got.A != 0xff {
				t.Errorf("(%d,%d) = %v, want %v", x, y, got, block)
			}
		}
	}

	// a fractional scale weights each source line by the area it covers:
	// the first destination pixel is half of 100 and all of 0.
	line := image.NewNRGBA(image.Rect(0, 0, 3, 1))
	for x, value := range []uint8{0, 100, 200} {
		line.SetNRGBA(x, 0, color.NRGBA{R: value, G: value, B: value, A: 0xff})
	}
	if got := resample(line, 2, 1); got.NRGBAAt(0, 0).R != 33 || got.NRGBAAt(1, 0).R != 167 {
		t.Errorf("fractional resample = %v, want 33 and 167", got)
	}
}

func TestOnePromptSharesTheWebBudget(t *testing.T) {
	m := newTestChatModel(t, &daemon.Session{ID: "s"})
	one := pastedImage{Bytes: MaxImageBytes}
	if !m.fitsOneMessage([]pastedImage{one, one, one, one}) {
		t.Fatal("four pictures at the byte budget were refused")
	}
	if m.fitsOneMessage([]pastedImage{one, one, one, one, one}) {
		t.Fatal("five pictures at the byte budget were allowed")
	}
	if len(m.Notices) != 1 || !strings.Contains(m.Notices[0].Message, "20 MiB") {
		t.Fatalf("notices = %+v, want one naming the budget", m.Notices)
	}
}

func sentBytes(t *testing.T, attachment *daemon.ImageAttachment) []byte {
	t.Helper()
	data, err := base64.StdEncoding.DecodeString(attachment.Data)
	if err != nil {
		t.Fatal(err)
	}
	return data
}
