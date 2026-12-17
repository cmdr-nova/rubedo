package config

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/spf13/pflag"
	"github.com/spf13/viper"
)

const (
	webBindKey = "web.bind_url"
	webAuthKey = "web.no_auth"
)

// WebGateway contains explicit settings only. The caller owns defaults and
// decides whether to reuse a running or installed gateway.
type WebGateway struct {
	BindURL *string
	NoAuth  *bool
}

// ReadWebGateway resolves flags, then environment, then the optional web.toml.
func ReadWebGateway(flags *pflag.FlagSet, useAmbient bool) (WebGateway, error) {
	settings := viper.New()
	if useAmbient {
		settings.SetEnvPrefix("ALBEDO")
		settings.SetEnvKeyReplacer(strings.NewReplacer(".", "_"))
		settings.AutomaticEnv()
		if !flags.Changed("bind-url") || !flags.Changed("no-auth") {
			settings.SetConfigFile(filepath.Join(HomeDir(), "web.toml"))
			if err := settings.ReadInConfig(); err != nil && !errors.Is(err, os.ErrNotExist) {
				return WebGateway{}, fmt.Errorf("read web gateway configuration: %w", err)
			}
		}
	}
	if err := settings.BindPFlag(webBindKey, flags.Lookup("bind-url")); err != nil {
		return WebGateway{}, err
	}
	if err := settings.BindPFlag(webAuthKey, flags.Lookup("no-auth")); err != nil {
		return WebGateway{}, err
	}
	var options WebGateway
	if settings.IsSet(webBindKey) {
		bindURL := settings.GetString(webBindKey)
		options.BindURL = &bindURL
	}
	if settings.IsSet(webAuthKey) {
		noAuth, err := strconv.ParseBool(settings.GetString(webAuthKey))
		if err != nil {
			return WebGateway{}, errors.New("web.no_auth must be true or false")
		}
		options.NoAuth = &noAuth
	}
	return options, nil
}
