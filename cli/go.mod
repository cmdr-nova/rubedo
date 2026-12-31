module albedo/cli

go 1.27.3

require (
	bloomfx.dev/bloom v0.0.0-alpha.18
	charm.land/bubbles/v2 v2.2.2
	charm.land/bubbletea/v2 v2.4.2
	charm.land/glamour/v2 v2.3.0
	charm.land/lipgloss/v2 v2.1.1
	github.com/alecthomas/chroma/v3 v3.1.1
	github.com/atotto/clipboard v0.1.4
	github.com/charmbracelet/ultraviolet v0.0.0-20261229074204-f495e02b24d4
	github.com/charmbracelet/x/ansi v0.12.4
	github.com/charmbracelet/x/term v0.2.2
	github.com/coder/acp-go-sdk v0.20.0
	github.com/doug/termtex v0.0.0-20260918165034-c407d5cf5251
	github.com/google/jsonschema-go v0.4.3
	github.com/google/uuid v1.6.0
	github.com/klauspost/compress v1.20.5
	github.com/lucasb-eyer/go-colorful v1.5.0
	github.com/mattn/go-isatty v0.0.24
	github.com/oapi-codegen/runtime v1.11.0
	github.com/rivo/uniseg v0.4.8-0.20261110175422-3a370411ca06
	github.com/spf13/cobra v1.10.2
	github.com/spf13/pflag v1.1.0
	github.com/spf13/viper v1.21.0
	github.com/yuin/goldmark v1.8.7
	go.yaml.in/yaml/v3 v3.0.6
	golang.org/x/sys v0.50.0
	golang.org/x/text v0.44.0
	pgregory.net/rapid v1.3.0
	rsc.io/qr v0.2.0
)

require (
	github.com/apapsch/go-jsonmerge/v2 v2.0.0 // indirect
	github.com/aymerick/douceur v0.2.0 // indirect
	github.com/bits-and-blooms/bitset v1.30.1 // indirect
	github.com/charmbracelet/colorprofile v0.4.3 // indirect
	github.com/charmbracelet/x/exp/slice v0.1.0 // indirect
	github.com/charmbracelet/x/termios v0.1.1 // indirect
	github.com/charmbracelet/x/windows v0.2.2 // indirect
	github.com/clipperhouse/displaywidth v0.11.0 // indirect
	github.com/clipperhouse/uax29/v2 v2.7.0 // indirect
	github.com/dlclark/regexp2/v2 v2.14.0 // indirect
	github.com/fsnotify/fsnotify v1.10.1 // indirect
	github.com/go-viper/mapstructure/v2 v2.5.0 // indirect
	github.com/gorilla/css v1.0.1 // indirect
	github.com/inconshreveable/mousetrap v1.1.0 // indirect
	github.com/mattn/go-runewidth v0.0.34 // indirect
	github.com/microcosm-cc/bluemonday v1.0.27 // indirect
	github.com/muesli/cancelreader v0.2.2 // indirect
	github.com/pelletier/go-toml/v2 v2.4.3 // indirect
	github.com/sagikazarmark/locafero v0.12.0 // indirect
	github.com/spf13/afero v1.16.1 // indirect
	github.com/spf13/cast v1.10.0 // indirect
	github.com/srwiley/oksvg v0.0.0-20221011165216-be6e8873101c // indirect
	github.com/srwiley/rasterx v0.0.0-20220730225603-2ab79fcdd4ef // indirect
	github.com/subosito/gotenv v1.6.0 // indirect
	github.com/xo/terminfo v1.3.1 // indirect
	github.com/yuin/goldmark-emoji v1.0.6 // indirect
	golang.org/x/image v0.45.0 // indirect
	golang.org/x/net v0.63.0 // indirect
	golang.org/x/sync v0.25.0 // indirect
)

// Our forks, see robot-docs/forks.md.
replace (
	charm.land/bubbletea/v2 => tangled.org/albedo.sh/bubbletea.git/v2 v2.0.0-20261231074734-13161d3df6b1
	charm.land/glamour/v2 => tangled.org/albedo.sh/glamour.git/v2 v2.0.0-20261231085634-17ddf8318a0c
	github.com/charmbracelet/ultraviolet => tangled.org/albedo.sh/ultraviolet.git v0.0.0-20261231074621-d91d7e3a81b5
)
