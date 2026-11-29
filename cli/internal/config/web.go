package config

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"

	"github.com/pelletier/go-toml/v2"
	"github.com/spf13/pflag"
)

// WebGateway contains explicit settings only. The caller owns defaults and
// decides whether to reuse a running or installed gateway.
type WebGateway struct {
	BindURL *string
	NoAuth  *bool
}

type webConfigFile struct {
	Web *struct {
		BindURL any `toml:"bind_url"`
		NoAuth  any `toml:"no_auth"`
	} `toml:"web"`
}

// ReadWebGateway resolves flags, then environment, then the optional web.toml.
func ReadWebGateway(flags *pflag.FlagSet, useAmbient bool) (WebGateway, error) {
	var options WebGateway
	if flags != nil {
		if flags.Changed("bind-url") {
			bindURL, err := flags.GetString("bind-url")
			if err != nil {
				return WebGateway{}, err
			}
			options.BindURL = &bindURL
		}
		if flags.Changed("no-auth") {
			noAuth, err := flags.GetBool("no-auth")
			if err != nil {
				return WebGateway{}, err
			}
			options.NoAuth = &noAuth
		}
	}
	if !useAmbient {
		return options, nil
	}
	if options.BindURL == nil {
		if value, ok := os.LookupEnv("ALBEDO_WEB_BIND_URL"); ok {
			options.BindURL = &value
		}
	}
	if options.NoAuth == nil {
		if value, ok := os.LookupEnv("ALBEDO_WEB_NO_AUTH"); ok {
			noAuth, err := parseWebNoAuth(value)
			if err != nil {
				return WebGateway{}, err
			}
			options.NoAuth = &noAuth
		}
	}
	if options.BindURL != nil && options.NoAuth != nil {
		return options, nil
	}
	data, err := os.ReadFile(filepath.Join(HomeDir(), "web.toml"))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return options, nil
		}
		return WebGateway{}, fmt.Errorf("read web gateway configuration: %w", err)
	}
	var doc webConfigFile
	if err := toml.Unmarshal(data, &doc); err != nil {
		return WebGateway{}, fmt.Errorf("read web gateway configuration: %w", err)
	}
	if doc.Web == nil {
		return options, nil
	}
	if options.BindURL == nil && doc.Web.BindURL != nil {
		bindURL, ok := doc.Web.BindURL.(string)
		if !ok {
			return WebGateway{}, errors.New("web.bind_url must be a string")
		}
		options.BindURL = &bindURL
	}
	if options.NoAuth == nil && doc.Web.NoAuth != nil {
		noAuth, err := parseWebNoAuth(doc.Web.NoAuth)
		if err != nil {
			return WebGateway{}, err
		}
		options.NoAuth = &noAuth
	}
	return options, nil
}

func parseWebNoAuth(value any) (bool, error) {
	switch v := value.(type) {
	case bool:
		return v, nil
	case string:
		parsed, err := strconv.ParseBool(v)
		if err == nil {
			return parsed, nil
		}
	}
	return false, errors.New("web.no_auth must be true or false")
}
