package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/spf13/pflag"
)

func TestSettingsValidatePreservesBedrockAPI(t *testing.T) {
	for _, api := range []string{"", "messages", "converse"} {
		t.Run(api, func(t *testing.T) {
			settings := Settings{Extension: "bedrock", API: api, Model: "  amazon.nova-pro-v1:0  ", Protocol: "chat_completions", AccountIDs: []string{"first", "second"}}
			validated, err := settings.Validate()
			if err != nil {
				t.Fatal(err)
			}
			if len(validated.AccountIDs) != 2 || validated.AccountIDs[0] != "first" || validated.AccountIDs[1] != "second" || validated.AccountID != nil || validated.API != api || validated.Extension != "bedrock" || validated.Model != "amazon.nova-pro-v1:0" || validated.Protocol != "chat_completions" {
				t.Fatalf("validation changed provider API or replay protocol: %+v", validated)
			}
		})
	}
}

func TestSettingsValidateRejectsUnknownBedrockAPI(t *testing.T) {
	for _, api := range []string{"converse_stream", "Converse", " converse", "converse ", "responses", "invoke_model", "messages\n"} {
		t.Run(api, func(t *testing.T) {
			_, err := (Settings{Extension: "bedrock", API: api, Model: "fixture", Protocol: "chat_completions"}).Validate()
			if err == nil {
				t.Fatalf("accepted unknown Bedrock API %q", api)
			}
		})
	}
}

func TestSettingsValidatePreservesOtherExtensionAPI(t *testing.T) {
	got, err := (Settings{Extension: "fixture-extension", API: "extension-owned", Model: "fixture", Protocol: "responses"}).Validate()
	if err != nil || got.API != "extension-owned" {
		t.Fatalf("lost unrelated extension API: %+v, %v", got, err)
	}
}

func TestHomeDir(t *testing.T) {
	abs := t.TempDir()
	t.Setenv("ALBEDO_HOME", abs)
	if got := HomeDir(); got != abs {
		t.Fatalf("HomeDir() = %q, want %q", got, abs)
	}

	parent := t.TempDir()
	t.Chdir(parent)
	t.Setenv("ALBEDO_HOME", "relative-home")
	if got, want := HomeDir(), filepath.Join(parent, "relative-home"); got != want {
		t.Fatalf("HomeDir() for relative path = %q, want %q", got, want)
	}

	userHome := t.TempDir()
	t.Setenv("HOME", userHome)
	t.Setenv("ALBEDO_HOME", "")
	if got, want := HomeDir(), filepath.Join(userHome, ".albedo"); got != want {
		t.Fatalf("HomeDir() fallback = %q, want %q", got, want)
	}
}

func newWebGatewayFlagSet(t *testing.T, args ...string) *pflag.FlagSet {
	t.Helper()
	flags := pflag.NewFlagSet("web", pflag.ContinueOnError)
	flags.String("bind-url", "", "")
	flags.Bool("no-auth", false, "")
	if err := flags.Parse(args); err != nil {
		t.Fatal(err)
	}
	return flags
}

func clearWebGatewayEnv(t *testing.T) {
	t.Helper()
	t.Setenv("ALBEDO_HOME", t.TempDir())
	for _, key := range []string{"ALBEDO_WEB_BIND_URL", "ALBEDO_WEB_NO_AUTH"} {
		if _, exists := os.LookupEnv(key); exists {
			t.Setenv(key, "")
		}
		if err := os.Unsetenv(key); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = os.Unsetenv(key)
		})
	}
}

func writeWebTOML(t *testing.T, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(HomeDir(), "web.toml"), []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestReadWebGatewayPrecedence(t *testing.T) {
	clearWebGatewayEnv(t)
	writeWebTOML(t, "[web]\nbind_url = \"http://10.0.0.1:4000\"\nno_auth = true\n")

	// Missing flags and env read web.toml.
	got, err := ReadWebGateway(newWebGatewayFlagSet(t), true)
	if err != nil {
		t.Fatal(err)
	}
	if got.BindURL == nil || *got.BindURL != "http://10.0.0.1:4000" || got.NoAuth == nil || !*got.NoAuth {
		t.Fatalf("from web.toml = %+v", got)
	}

	// Environment overrides web.toml.
	t.Setenv("ALBEDO_WEB_BIND_URL", "http://127.0.0.1:5000")
	t.Setenv("ALBEDO_WEB_NO_AUTH", "false")
	got, err = ReadWebGateway(newWebGatewayFlagSet(t), true)
	if err != nil {
		t.Fatal(err)
	}
	if got.BindURL == nil || *got.BindURL != "http://127.0.0.1:5000" || got.NoAuth == nil || *got.NoAuth {
		t.Fatalf("from env = %+v", got)
	}

	// Flags override both environment and web.toml.
	got, err = ReadWebGateway(newWebGatewayFlagSet(t, "--bind-url", "http://0.0.0.0:6000", "--no-auth=true"), true)
	if err != nil {
		t.Fatal(err)
	}
	if got.BindURL == nil || *got.BindURL != "http://0.0.0.0:6000" || got.NoAuth == nil || !*got.NoAuth {
		t.Fatalf("from flags = %+v", got)
	}
}

func TestReadWebGatewayIgnoresAmbientWhenDisabled(t *testing.T) {
	clearWebGatewayEnv(t)
	t.Setenv("ALBEDO_WEB_BIND_URL", "http://127.0.0.1:5000")
	t.Setenv("ALBEDO_WEB_NO_AUTH", "not-a-bool")
	writeWebTOML(t, "invalid toml = [")

	got, err := ReadWebGateway(newWebGatewayFlagSet(t), false)
	if err != nil {
		t.Fatal(err)
	}
	if got.BindURL != nil || got.NoAuth != nil {
		t.Fatalf("useAmbient=false read ambient config: %+v", got)
	}

	got, err = ReadWebGateway(newWebGatewayFlagSet(t, "--bind-url", "http://127.0.0.1:7000", "--no-auth=false"), false)
	if err != nil {
		t.Fatal(err)
	}
	if got.BindURL == nil || *got.BindURL != "http://127.0.0.1:7000" || got.NoAuth == nil || *got.NoAuth {
		t.Fatalf("useAmbient=false lost flags: %+v", got)
	}
}

func TestReadWebGatewaySkipsWebTOMLWhenResolved(t *testing.T) {
	clearWebGatewayEnv(t)
	writeWebTOML(t, "invalid toml = [")

	t.Setenv("ALBEDO_WEB_BIND_URL", "http://127.0.0.1:5000")
	t.Setenv("ALBEDO_WEB_NO_AUTH", "true")
	if _, err := ReadWebGateway(newWebGatewayFlagSet(t), true); err != nil {
		t.Fatalf("read web.toml even though env resolved both keys: %v", err)
	}

	clearWebGatewayEnv(t)
	writeWebTOML(t, "invalid toml = [")
	if _, err := ReadWebGateway(newWebGatewayFlagSet(t, "--bind-url", "http://127.0.0.1:5000", "--no-auth=false"), true); err != nil {
		t.Fatalf("read web.toml even though flags resolved both keys: %v", err)
	}
}

func TestReadWebGatewayEmptyBindURLEnvIsSet(t *testing.T) {
	clearWebGatewayEnv(t)
	writeWebTOML(t, "[web]\nbind_url = \"http://10.0.0.1:4000\"\n")
	t.Setenv("ALBEDO_WEB_BIND_URL", "")

	got, err := ReadWebGateway(newWebGatewayFlagSet(t), true)
	if err != nil {
		t.Fatal(err)
	}
	if got.BindURL == nil || *got.BindURL != "" {
		t.Fatalf("empty ALBEDO_WEB_BIND_URL = %v, want non-nil empty string", got.BindURL)
	}
	if got.NoAuth != nil {
		t.Fatalf("unexpected NoAuth = %v", got.NoAuth)
	}
}

func TestReadWebGatewayNoAuthTypesAndValidation(t *testing.T) {
	for _, tc := range []struct {
		name string
		toml string
		want bool
	}{
		{name: "bool true", toml: "[web]\nno_auth = true\n", want: true},
		{name: "bool false", toml: "[web]\nno_auth = false\n", want: false},
		{name: "string true", toml: "[web]\nno_auth = \"true\"\n", want: true},
		{name: "string false", toml: "[web]\nno_auth = \"false\"\n", want: false},
		{name: "string 1", toml: "[web]\nno_auth = \"1\"\n", want: true},
		{name: "string 0", toml: "[web]\nno_auth = \"0\"\n", want: false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			clearWebGatewayEnv(t)
			writeWebTOML(t, tc.toml)
			got, err := ReadWebGateway(newWebGatewayFlagSet(t), true)
			if err != nil {
				t.Fatal(err)
			}
			if got.NoAuth == nil || *got.NoAuth != tc.want {
				t.Fatalf("NoAuth = %v, want %v", got.NoAuth, tc.want)
			}
		})
	}

	for _, tc := range []struct {
		name string
		toml string
	}{
		{name: "invalid string", toml: "[web]\nno_auth = \"yes\"\n"},
		{name: "empty string", toml: "[web]\nno_auth = \"\"\n"},
		{name: "integer", toml: "[web]\nno_auth = 1\n"},
		{name: "array", toml: "[web]\nno_auth = [true]\n"},
	} {
		t.Run("reject toml "+tc.name, func(t *testing.T) {
			clearWebGatewayEnv(t)
			writeWebTOML(t, tc.toml)
			_, err := ReadWebGateway(newWebGatewayFlagSet(t), true)
			if err == nil || err.Error() != "web.no_auth must be true or false" {
				t.Fatalf("err = %v, want web.no_auth must be true or false", err)
			}
		})
	}

	for _, value := range []string{"", "yes", "2"} {
		t.Run("reject env "+value, func(t *testing.T) {
			clearWebGatewayEnv(t)
			t.Setenv("ALBEDO_WEB_NO_AUTH", value)
			_, err := ReadWebGateway(newWebGatewayFlagSet(t), true)
			if err == nil || err.Error() != "web.no_auth must be true or false" {
				t.Fatalf("err = %v, want web.no_auth must be true or false", err)
			}
		})
	}

	t.Run("reject non-string bind_url in toml", func(t *testing.T) {
		clearWebGatewayEnv(t)
		writeWebTOML(t, "[web]\nbind_url = 4317\n")
		if _, err := ReadWebGateway(newWebGatewayFlagSet(t), true); err == nil {
			t.Fatal("accepted non-string bind_url in web.toml")
		}
	})

	t.Run("wrap malformed toml error", func(t *testing.T) {
		clearWebGatewayEnv(t)
		writeWebTOML(t, "[web\n")
		_, err := ReadWebGateway(newWebGatewayFlagSet(t), true)
		if err == nil || !strings.HasPrefix(err.Error(), "read web gateway configuration: ") {
			t.Fatalf("err = %v, want read web gateway configuration prefix", err)
		}
	})
}
