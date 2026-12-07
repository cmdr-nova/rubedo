package cli

import (
	"github.com/spf13/cobra"

	"albedo/cli/internal/acp"
	"albedo/cli/internal/app"
)

func acpCommand(service *app.Service) *cobra.Command {
	return &cobra.Command{Use: "acp", Short: "serve Agent Client Protocol over stdio", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		// The adapter owns its stdout writes and their failures. A write the
		// editor stopped reading blocks forever; through the checked wrapper
		// it would hold the lock Execute needs to finish, so the adapter
		// could never exit.
		output := cmd.OutOrStdout()
		if checked, ok := output.(*checkedWriter); ok {
			output = preserveFile(checked)
		}
		return acp.Run(cmd.Context(), cmd.InOrStdin(), output, cmd.ErrOrStderr(), "dev", acp.AppConnector(service))
	}}
}
