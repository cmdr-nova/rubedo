package config

import "golang.org/x/sys/windows"

// shellOpen asks Windows to open link with its default handler, the
// browser, through ShellExecute: no command line is built, so no program
// reparses the link and rundll32's limit of about 2,083 characters does
// not apply.
func shellOpen(link string) {
	verb, err := windows.UTF16PtrFromString("open")
	if err != nil {
		return
	}
	file, err := windows.UTF16PtrFromString(link)
	if err != nil {
		return
	}
	_ = windows.ShellExecute(0, verb, file, nil, nil, windows.SW_SHOWNORMAL)
}
