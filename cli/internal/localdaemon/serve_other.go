//go:build !unix

package localdaemon

import (
	"context"
	"errors"
)

func Serve(context.Context, LocalOptions) error { return errors.New("daemon services require Linux") }

func ValidateServiceLauncher(LocalOptions) error { return errors.New("daemon services require Linux") }
