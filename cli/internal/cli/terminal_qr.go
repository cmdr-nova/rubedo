package cli

import (
	"io"
	"os"

	"albedo/cli/internal/qr"

	"github.com/charmbracelet/x/term"
)

// windowSize reports the size of the terminal output writes to, or false when
// it is not a terminal. Tests replace it.
var windowSize = func(output io.Writer) (width, height int, ok bool) {
	file, isFile := output.(*os.File)
	if !isFile {
		return 0, 0, false
	}
	width, height, err := term.GetSize(file.Fd())
	return width, height, err == nil
}

// terminalSize is windowSize of the stream behind a command's writer.
func terminalSize(output io.Writer) (width, height int, ok bool) {
	if writer, isChecked := output.(*checkedWriter); isChecked {
		output = writer.Writer
	}
	return windowSize(output)
}

// terminalQR is the QR code for link when output is a terminal. A window too
// small for the code still gets it: the user can make the window larger and
// scroll back, and cannot ask for a code that was left out.
func terminalQR(output io.Writer, link string) string {
	if _, _, ok := terminalSize(output); !ok {
		return ""
	}
	code, err := qr.Encode(link)
	if err != nil {
		return ""
	}
	return code.Render()
}
