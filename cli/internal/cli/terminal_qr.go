package cli

import (
	"io"
	"os"

	"albedo/cli/internal/terminalui/qr"

	"github.com/charmbracelet/x/term"
)

// isTerminal reports whether output writes to a terminal, by asking for its
// window size. Tests replace it.
var isTerminal = func(output io.Writer) bool {
	file, isFile := output.(*os.File)
	if !isFile {
		return false
	}
	_, _, err := term.GetSize(file.Fd())
	return err == nil
}

// writesToTerminal is isTerminal of the stream behind a command's writer.
func writesToTerminal(output io.Writer) bool {
	if writer, isChecked := output.(*checkedWriter); isChecked {
		output = writer.Writer
	}
	return isTerminal(output)
}

// terminalQR is the QR code for link when output is a terminal. A window too
// small for the code still gets it: the user can make the window larger and
// scroll back, and cannot ask for a code that was left out.
func terminalQR(output io.Writer, link string) string {
	if !writesToTerminal(output) {
		return ""
	}
	code, err := qr.Encode(link)
	if err != nil {
		return ""
	}
	return code.Render()
}
