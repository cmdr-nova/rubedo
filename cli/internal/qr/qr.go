// Package qr encodes short text as a QR code and draws it with terminal
// half blocks. It encodes at error correction level L up to 520 bytes to
// accommodate browser pairing links.
package qr

import (
	"errors"
	"strings"

	rscqr "rsc.io/qr"
)

// Code is a square grid of modules; true is dark.
type Code [][]bool

// Encode builds the smallest symbol that holds text.
func Encode(text string) (Code, error) {
	if len(text) > 520 {
		return nil, errors.New("qr: text is too long")
	}
	symbol, err := rscqr.Encode(text, rscqr.L)
	if err != nil {
		return nil, err
	}
	rows := make(Code, symbol.Size)
	for y := range symbol.Size {
		rows[y] = make([]bool, symbol.Size)
		for x := range symbol.Size {
			rows[y][x] = symbol.Black(x, y)
		}
	}
	return rows, nil
}

const border = 2

// Render draws the code black on white, two module rows to a line, with a
// two-module white border. The colours are set explicitly so it scans on a
// dark theme too.
func (c Code) Render() string {
	dark := func(x, y int) bool {
		return x >= 0 && y >= 0 && y < len(c) && x < len(c) && c[y][x]
	}
	var out strings.Builder
	for y := -border; y < len(c)+border; y += 2 {
		out.WriteString("\x1b[30;47m")
		for x := -border; x < len(c)+border; x++ {
			switch top, bottom := dark(x, y), dark(x, y+1); {
			case top && bottom:
				out.WriteString("█")
			case top:
				out.WriteString("▀")
			case bottom:
				out.WriteString("▄")
			default:
				out.WriteByte(' ')
			}
		}
		out.WriteString("\x1b[0m\n")
	}
	return out.String()
}
