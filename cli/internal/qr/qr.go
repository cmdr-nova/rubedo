// Package qr encodes short text as a QR code and draws it with terminal
// half blocks. It writes byte mode at error correction level L, versions 1 to
// 15 (up to 520 bytes), to accommodate browser pairing links.
package qr

import (
	"errors"
	"strings"
)

// version describes one symbol size at level L: its blocks of data
// codewords, `short` of them in the first group and `long` in the second.
type version struct {
	ecPerBlock   int
	shortBlocks  int
	shortData    int
	longBlocks   int
	alignment    []int
	dataCapacity int
}

var versions = [...]version{
	1:  {7, 1, 19, 0, nil, 19},
	2:  {10, 1, 34, 0, []int{6, 18}, 34},
	3:  {15, 1, 55, 0, []int{6, 22}, 55},
	4:  {20, 1, 80, 0, []int{6, 26}, 80},
	5:  {26, 1, 108, 0, []int{6, 30}, 108},
	6:  {18, 2, 68, 0, []int{6, 34}, 136},
	7:  {20, 2, 78, 0, []int{6, 22, 38}, 156},
	8:  {24, 2, 97, 0, []int{6, 24, 42}, 194},
	9:  {30, 2, 116, 0, []int{6, 26, 46}, 232},
	10: {18, 2, 68, 2, []int{6, 28, 50}, 274},
	11: {20, 4, 81, 0, []int{6, 30, 54}, 324},
	12: {24, 2, 92, 2, []int{6, 32, 58}, 370},
	13: {26, 4, 107, 0, []int{6, 34, 62}, 428},
	14: {30, 3, 115, 1, []int{6, 26, 46, 66}, 461},
	15: {22, 5, 87, 1, []int{6, 26, 48, 70}, 523},
}

// Code is a square grid of modules; true is dark.
type Code [][]bool

// Encode builds the smallest symbol that holds text.
func Encode(text string) (Code, error) {
	data := []byte(text)
	for number := 1; number < len(versions); number++ {
		countBits := 8
		if number >= 10 {
			countBits = 16
		}
		if 4+countBits+8*len(data) > 8*versions[number].dataCapacity {
			continue
		}
		return build(number, codewords(number, countBits, data)), nil
	}
	return nil, errors.New("qr: text is too long")
}

type bits []bool

func (b *bits) add(value, count int) {
	for i := count - 1; i >= 0; i-- {
		*b = append(*b, value>>i&1 == 1)
	}
}

// codewords is the data of a symbol, padded, with error correction appended
// and the blocks interleaved.
func codewords(number, countBits int, text []byte) []byte {
	info := versions[number]
	var stream bits
	stream.add(0b0100, 4)
	stream.add(len(text), countBits)
	for _, c := range text {
		stream.add(int(c), 8)
	}
	capacity := 8 * info.dataCapacity
	stream.add(0, min(4, capacity-len(stream)))
	stream.add(0, (8-len(stream)%8)%8)
	for pad := 0xEC; len(stream) < capacity; pad ^= 0xEC ^ 0x11 {
		stream.add(pad, 8)
	}
	data := make([]byte, len(stream)/8)
	for i, bit := range stream {
		if bit {
			data[i/8] |= 0x80 >> (i % 8)
		}
	}

	var blocks, corrections [][]byte
	rest := data
	for i := 0; i < info.shortBlocks+info.longBlocks; i++ {
		size := info.shortData
		if i >= info.shortBlocks {
			size++
		}
		blocks = append(blocks, rest[:size])
		corrections = append(corrections, remainder(rest[:size], info.ecPerBlock))
		rest = rest[size:]
	}
	var out []byte
	for i := 0; i < info.shortData+1; i++ {
		for _, block := range blocks {
			if i < len(block) {
				out = append(out, block[i])
			}
		}
	}
	for i := 0; i < info.ecPerBlock; i++ {
		for _, correction := range corrections {
			out = append(out, correction[i])
		}
	}
	return out
}

// remainder is the Reed-Solomon check bytes of data over GF(256).
func remainder(data []byte, count int) []byte {
	generator := make([]byte, count)
	generator[count-1] = 1
	root := byte(1)
	for range count {
		for j := range generator {
			generator[j] = multiply(generator[j], root)
			if j+1 < count {
				generator[j] ^= generator[j+1]
			}
		}
		root = multiply(root, 2)
	}
	result := make([]byte, count)
	for _, b := range data {
		factor := b ^ result[0]
		copy(result, result[1:])
		result[count-1] = 0
		for i := range result {
			result[i] ^= multiply(generator[i], factor)
		}
	}
	return result
}

func multiply(x, y byte) byte {
	var product byte
	for i := 7; i >= 0; i-- {
		carry := product >> 7
		product = product<<1 ^ carry*0x1D
		product ^= (y >> i & 1) * x
	}
	return product
}

type symbol struct {
	size     int
	modules  Code
	function [][]bool
}

func (s *symbol) set(x, y int, dark bool) {
	if x < 0 || y < 0 || x >= s.size || y >= s.size {
		return
	}
	s.modules[y][x] = dark
	s.function[y][x] = true
}

func build(number int, data []byte) Code {
	size := 17 + 4*number
	s := &symbol{size: size, modules: grid(size), function: grid(size)}
	s.drawFunctionPatterns(number)
	s.place(data)

	best, bestPenalty := -1, 0
	for mask := range 8 {
		s.applyMask(mask)
		s.drawFormat(mask)
		if penalty := s.penalty(); best < 0 || penalty < bestPenalty {
			best, bestPenalty = mask, penalty
		}
		s.applyMask(mask)
	}
	s.applyMask(best)
	s.drawFormat(best)
	return s.modules
}

func grid(size int) [][]bool {
	rows := make([][]bool, size)
	for i := range rows {
		rows[i] = make([]bool, size)
	}
	return rows
}

func (s *symbol) drawFunctionPatterns(number int) {
	for i := range s.size {
		s.set(6, i, i%2 == 0)
		s.set(i, 6, i%2 == 0)
	}
	for _, corner := range [][2]int{{3, 3}, {s.size - 4, 3}, {3, s.size - 4}} {
		for dy := -4; dy <= 4; dy++ {
			for dx := -4; dx <= 4; dx++ {
				distance := max(abs(dx), abs(dy))
				s.set(corner[0]+dx, corner[1]+dy, distance != 2 && distance != 4)
			}
		}
	}
	positions := versions[number].alignment
	for i, x := range positions {
		for j, y := range positions {
			if (i == 0 && j == 0) || (i == 0 && j == len(positions)-1) || (i == len(positions)-1 && j == 0) {
				continue
			}
			for dy := -2; dy <= 2; dy++ {
				for dx := -2; dx <= 2; dx++ {
					s.set(x+dx, y+dy, max(abs(dx), abs(dy)) != 1)
				}
			}
		}
	}
	s.drawFormat(0)
	if number >= 7 {
		check := number
		for range 12 {
			check = check<<1 ^ (check>>11)*0x1F25
		}
		info := number<<12 | check
		for i := range 18 {
			dark := info>>i&1 == 1
			a, b := s.size-11+i%3, i/3
			s.set(a, b, dark)
			s.set(b, a, dark)
		}
	}
}

// drawFormat writes the error correction level (L) and mask, twice.
func (s *symbol) drawFormat(mask int) {
	data := 0b01<<3 | mask
	check := data
	for range 10 {
		check = check<<1 ^ (check>>9)*0x537
	}
	info := (data<<10 | check) ^ 0x5412
	bit := func(i int) bool { return info>>i&1 == 1 }
	for i := range 6 {
		s.set(8, i, bit(i))
	}
	s.set(8, 7, bit(6))
	s.set(8, 8, bit(7))
	s.set(7, 8, bit(8))
	for i := 9; i < 15; i++ {
		s.set(14-i, 8, bit(i))
	}
	for i := range 8 {
		s.set(s.size-1-i, 8, bit(i))
	}
	for i := 8; i < 15; i++ {
		s.set(8, s.size-15+i, bit(i))
	}
	s.set(8, s.size-8, true)
}

// place lays the codewords in the zigzag of two-module columns.
func (s *symbol) place(data []byte) {
	i := 0
	for right := s.size - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		for vertical := range s.size {
			for j := range 2 {
				x := right - j
				y := vertical
				if (right+1)&2 == 0 {
					y = s.size - 1 - vertical
				}
				if !s.function[y][x] && i < len(data)*8 {
					s.modules[y][x] = data[i/8]>>(7-i%8)&1 == 1
					i++
				}
			}
		}
	}
}

func (s *symbol) applyMask(mask int) {
	for y := range s.size {
		for x := range s.size {
			if s.function[y][x] {
				continue
			}
			var flip bool
			switch mask {
			case 0:
				flip = (x+y)%2 == 0
			case 1:
				flip = y%2 == 0
			case 2:
				flip = x%3 == 0
			case 3:
				flip = (x+y)%3 == 0
			case 4:
				flip = (x/3+y/2)%2 == 0
			case 5:
				flip = x*y%2+x*y%3 == 0
			case 6:
				flip = (x*y%2+x*y%3)%2 == 0
			case 7:
				flip = ((x+y)%2+x*y%3)%2 == 0
			}
			s.modules[y][x] = s.modules[y][x] != flip
		}
	}
}

// penalty scores a masked symbol by the four rules of the standard; lower
// reads better.
func (s *symbol) penalty() int {
	total := 0
	dark := 0
	for y := range s.size {
		for x := range s.size {
			if s.modules[y][x] {
				dark++
			}
			if x+1 < s.size && y+1 < s.size {
				c := s.modules[y][x]
				if c == s.modules[y][x+1] && c == s.modules[y+1][x] && c == s.modules[y+1][x+1] {
					total += 3
				}
			}
		}
	}
	for _, vertical := range []bool{false, true} {
		for a := range s.size {
			line := make([]bool, s.size)
			for b := range s.size {
				if vertical {
					line[b] = s.modules[b][a]
				} else {
					line[b] = s.modules[a][b]
				}
			}
			total += linePenalty(line)
		}
	}
	// Ten points for each whole 5% the dark share strays from half.
	modules := s.size * s.size
	return total + 10*((abs(dark*20-modules*10)+modules-1)/modules-1)
}

func linePenalty(line []bool) int {
	total := 0
	run := 1
	for i := 1; i <= len(line); i++ {
		if i < len(line) && line[i] == line[i-1] {
			run++
			continue
		}
		if run >= 5 {
			total += 3 + run - 5
		}
		run = 1
	}
	patterns := [2]string{"10111010000", "00001011101"}
	var text strings.Builder
	for _, dark := range line {
		if dark {
			text.WriteByte('1')
		} else {
			text.WriteByte('0')
		}
	}
	for _, pattern := range patterns {
		for i := 0; i+len(pattern) <= text.Len(); i++ {
			if text.String()[i:i+len(pattern)] == pattern {
				total += 40
			}
		}
	}
	return total
}

func abs(n int) int {
	if n < 0 {
		return -n
	}
	return n
}

const border = 2

// RenderSize reports the columns and lines occupied by Render.
func (c Code) RenderSize() (columns, lines int) {
	columns = len(c) + 2*border
	return columns, (columns + 1) / 2
}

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
