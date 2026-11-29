package cli

import (
	"io"
	"os"

	"albedo/cli/internal/qr"

	"github.com/charmbracelet/x/term"
)

func terminalQR(output io.Writer, link string) string {
	if writer, ok := output.(*checkedWriter); ok {
		output = preserveFile(writer)
	}
	file, ok := output.(*os.File)
	if !ok {
		return ""
	}
	width, height, err := term.GetSize(file.Fd())
	if err != nil {
		return ""
	}
	code, err := qr.Encode(link)
	if err != nil {
		return ""
	}
	columns, rows := code.RenderSize()
	if columns > width || rows > height {
		return ""
	}
	return code.Render()
}
