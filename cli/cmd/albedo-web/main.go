package main

import (
	"albedo/cli/internal/cli"
	"albedo/cli/internal/entrypoint"
)

var buildRoot string

func main() { entrypoint.Main(cli.WebRoot, buildRoot, false) }
