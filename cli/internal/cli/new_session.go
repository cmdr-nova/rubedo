package cli

import (
	"errors"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"github.com/spf13/cobra"

	"albedo/cli/internal/app"
	"albedo/cli/internal/platform/component"
)

func newSessionCommand(deps Dependencies) *cobra.Command {
	var prompt, persona, model, cyberAccess string
	cmd := &cobra.Command{Use: "new [workspace]", Short: "start a fresh session", Args: cobra.MaximumNArgs(1), RunE: func(cmd *cobra.Command, args []string) error {
		if !cmd.Flags().Changed("prompt") {
			if cmd.Flags().Changed("persona") || cmd.Flags().Changed("model") {
				return errors.New("--persona and --model require --prompt")
			}
			forwarded := append([]string{"new"}, args...)
			if cmd.Flags().Changed("cyber-access") {
				forwarded = append(forwarded, "--cyber-access", cyberAccess)
			}
			return component.Exec("tui", "albedo", forwarded)
		}
		if prompt == "" {
			return errors.New("--prompt must not be empty")
		}
		access, err := parseCyberAccess(cmd, cyberAccess)
		if err != nil {
			return err
		}
		workspace := deps.Workspace
		if len(args) > 0 {
			workspace = args[0]
		}
		ctx, stop := signal.NotifyContext(cmd.Context(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		result, err := deps.Application.RunPrompt(ctx, app.PromptOptions{Prompt: prompt, Workspace: workspace, Persona: persona, Model: model, CyberAccess: access.value})
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(cmd.OutOrStdout(), result.Answer)
		return err
	}}
	cmd.Flags().StringVarP(&prompt, "prompt", "p", "", "first prompt to send")
	cmd.Flags().StringVar(&persona, "persona", "", "persona id to pin to the new session")
	cmd.Flags().StringVarP(&model, "model", "m", "", "model id or provider/model (overrides the persona default)")
	cmd.Flags().StringVar(&cyberAccess, "cyber-access", "", "daybreak_blue or standard")
	return cmd
}
