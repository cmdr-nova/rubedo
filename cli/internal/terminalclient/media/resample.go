package media

import (
	"image"
	"math"
)

// span is one source line's share of a destination line.
type span struct {
	at     int
	weight float64
}

// resample scales src to width by height, averaging each destination pixel
// over the source area it covers, so downscaled text stays legible.
func resample(src image.Image, width, height int) *image.NRGBA {
	bounds := src.Bounds()
	cols, rows := spans(bounds.Dx(), width), spans(bounds.Dy(), height)
	dst := image.NewNRGBA(image.Rect(0, 0, width, height))
	// every destination pixel covers the same area of the source.
	area := float64(bounds.Dx()) * float64(bounds.Dy()) / (float64(width) * float64(height))
	sum := make([]float64, width*4)
	for y := range height {
		clear(sum)
		for _, row := range rows[y] {
			source := bounds.Min.Y + row.at
			for x := range width {
				var r, g, b, a float64
				for _, col := range cols[x] {
					cr, cg, cb, ca := src.At(bounds.Min.X+col.at, source).RGBA()
					r += float64(cr) * col.weight
					g += float64(cg) * col.weight
					b += float64(cb) * col.weight
					a += float64(ca) * col.weight
				}
				sum[x*4] += r * row.weight
				sum[x*4+1] += g * row.weight
				sum[x*4+2] += b * row.weight
				sum[x*4+3] += a * row.weight
			}
		}
		for x := range width {
			// the accumulators are premultiplied 16-bit values, as NRGBA's
			// channels are not.
			alpha := sum[x*4+3] / area
			if alpha <= 0 {
				continue
			}
			at := dst.PixOffset(x, y)
			dst.Pix[at] = straight(sum[x*4]/area, alpha)
			dst.Pix[at+1] = straight(sum[x*4+1]/area, alpha)
			dst.Pix[at+2] = straight(sum[x*4+2]/area, alpha)
			dst.Pix[at+3] = to8(alpha / 256)
		}
	}
	return dst
}

// straight unpremultiplies one channel, as color.NRGBA holds it.
func straight(channel, alpha float64) uint8 {
	return to8(channel * 0xffff / alpha / 256)
}

// to8 truncates a 16-bit channel to the byte NRGBA holds, as the color
// package's own conversion does.
func to8(value float64) uint8 {
	return uint8(max(0, min(255, value)))
}

// spans splits src lines into dst lines, each source line weighted by how much
// of it the destination line covers.
func spans(src, dst int) [][]span {
	out := make([][]span, dst)
	for i := range dst {
		start := float64(i) * float64(src) / float64(dst)
		end := float64(i+1) * float64(src) / float64(dst)
		for at := int(start); at < src && float64(at) < end; at++ {
			if weight := math.Min(end, float64(at+1)) - math.Max(start, float64(at)); weight > 0 {
				out[i] = append(out[i], span{at, weight})
			}
		}
	}
	return out
}
