package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"albedo/cli/internal/app"
	"albedo/cli/internal/daemon"
)

func newPersonas(deps Dependencies) *cobra.Command {
	cmd := &cobra.Command{
		Use:   "personas",
		Short: "manage reusable agent personas",
		Args:  cobra.NoArgs,
	}
	cmd.AddCommand(
		personasList(deps),
		personasImport(deps),
		personasExport(deps),
		personasDelete(deps),
		personasReload(deps),
		personasSelect(deps),
	)
	return cmd
}

func personaConnection(ctx context.Context, service *app.Service) (*daemon.Connection, error) {
	if service == nil || service.Connect == nil {
		return nil, errors.New("daemon connection unavailable")
	}
	return service.Connect(ctx)
}

func personaWorkspace(deps Dependencies, global bool) string {
	if global {
		return ""
	}
	return deps.Workspace
}

func personasList(deps Dependencies) *cobra.Command {
	var global bool
	cmd := &cobra.Command{
		Use:   "list",
		Short: "list available personas",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			conn, err := personaConnection(cmd.Context(), deps.Application)
			if err != nil {
				return err
			}
			items, err := daemon.ListPersonas(cmd.Context(), conn, personaWorkspace(deps, global))
			if err != nil {
				return err
			}
			if len(items) == 0 {
				_, err = fmt.Fprintln(cmd.OutOrStdout(), "No personas found.")
				return err
			}
			for _, p := range items {
				scope := "workspace"
				if p.Workspace == "" {
					scope = "global"
				}
				if _, err := fmt.Fprintf(cmd.OutOrStdout(), "%-20s %s  [%s]\n", p.ID, p.Name, scope); err != nil {
					return err
				}
			}
			return nil
		},
	}
	cmd.Flags().BoolVar(&global, "global", false, "list the global catalog")
	return cmd
}

func personasImport(deps Dependencies) *cobra.Command {
	var global, replace bool
	cmd := &cobra.Command{
		Use:   "import <file.md>",
		Short: "import a persona definition",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			conn, err := personaConnection(cmd.Context(), deps.Application)
			if err != nil {
				return err
			}
			scope := personaWorkspace(deps, global)
			etag := ""
			if replace {
				slug := strings.TrimSuffix(filepath.Base(args[0]), filepath.Ext(args[0]))
				_, etag, err = daemon.GetPersona(cmd.Context(), conn, scope, slug)
				if err != nil {
					return err
				}
			}
			source, err := filepath.Abs(args[0])
			if err != nil {
				return err
			}
			if strings.HasPrefix(args[0], "~/") {
				home, homeErr := os.UserHomeDir()
				if homeErr != nil {
					return homeErr
				}
				source = filepath.Join(home, strings.TrimPrefix(args[0], "~/"))
			}
			persona, _, err := daemon.ImportPersona(cmd.Context(), conn, scope, source, etag)
			if err != nil {
				return err
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Imported %s (revision %d).\n", persona.ID, persona.Revision)
			return err
		},
	}
	cmd.Flags().BoolVar(&global, "global", false, "import into the global catalog")
	cmd.Flags().BoolVar(&replace, "replace", false, "replace the matching existing persona")
	return cmd
}

func personasExport(deps Dependencies) *cobra.Command {
	var global bool
	cmd := &cobra.Command{
		Use:   "export <id> [file.md]",
		Short: "export a flattened persona definition",
		Args:  cobra.RangeArgs(1, 2),
		RunE: func(cmd *cobra.Command, args []string) error {
			conn, err := personaConnection(cmd.Context(), deps.Application)
			if err != nil {
				return err
			}
			data, err := daemon.ExportPersona(cmd.Context(), conn, personaWorkspace(deps, global), args[0])
			if err != nil {
				return err
			}
			if len(args) == 1 {
				_, err = fmt.Fprint(cmd.OutOrStdout(), data.Content)
				return err
			}
			file, err := os.OpenFile(args[1], os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
			if err != nil {
				return err
			}
			_, err = file.WriteString(data.Content)
			return errors.Join(err, file.Close())
		},
	}
	cmd.Flags().BoolVar(&global, "global", false, "export from the global catalog")
	return cmd
}

func personasDelete(deps Dependencies) *cobra.Command {
	var global bool
	cmd := &cobra.Command{
		Use:   "delete <id>",
		Short: "archive a persona",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			conn, err := personaConnection(cmd.Context(), deps.Application)
			if err != nil {
				return err
			}
			scope := personaWorkspace(deps, global)
			_, etag, err := daemon.GetPersona(cmd.Context(), conn, scope, args[0])
			if err != nil {
				return err
			}
			if err = daemon.ArchivePersona(cmd.Context(), conn, scope, args[0], etag); err != nil {
				return err
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Archived %s.\n", args[0])
			return err
		},
	}
	cmd.Flags().BoolVar(&global, "global", false, "archive from the global catalog")
	return cmd
}

func personasReload(deps Dependencies) *cobra.Command {
	var global bool
	cmd := &cobra.Command{
		Use:   "reload",
		Short: "import changed conventional persona files without overwriting catalog edits",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			conn, err := personaConnection(cmd.Context(), deps.Application)
			if err != nil {
				return err
			}
			result, err := daemon.ReloadPersonas(cmd.Context(), conn, personaWorkspace(deps, global))
			if err != nil {
				return err
			}
			_, err = fmt.Fprintln(cmd.OutOrStdout(), result.Message())
			if err != nil {
				return err
			}
			if len(result.Conflicts) != 0 || len(result.Errors) != 0 {
				return errors.New("some persona files were not imported; inspect the reported conflicts or errors")
			}
			return nil
		},
	}
	cmd.Flags().BoolVar(&global, "global", false, "reload personal persona files only")
	return cmd
}

func personasSelect(deps Dependencies) *cobra.Command {
	var clearPersona, defaults bool
	cmd := &cobra.Command{
		Use:   "select <session> [persona]",
		Short: "select or refresh an idle session's persona",
		Args:  cobra.RangeArgs(1, 2),
		RunE: func(cmd *cobra.Command, args []string) error {
			if len(args) == 1 && !clearPersona {
				return errors.New("provide a persona ID or --clear")
			}
			if len(args) == 2 && clearPersona {
				return errors.New("do not combine a persona ID with --clear")
			}
			if clearPersona && defaults {
				return errors.New("--apply-defaults requires a selected persona")
			}
			conn, err := personaConnection(cmd.Context(), deps.Application)
			if err != nil {
				return err
			}
			session, err := daemon.GetSession(cmd.Context(), conn, args[0])
			if err != nil {
				return err
			}
			id := ""
			if !clearPersona {
				id = args[1]
			}
			updated, err := daemon.SelectSessionPersona(cmd.Context(), conn, session, id, defaults)
			if err != nil {
				return err
			}
			name := updated.AssistantName
			if name == "" {
				name = "No persona"
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "%s selected for %s.\n", name, updated.ID)
			return err
		},
	}
	cmd.Flags().BoolVar(&clearPersona, "clear", false, "restore standard session instructions")
	cmd.Flags().BoolVar(&defaults, "apply-defaults", false, "apply the persona's available model and effort defaults")
	return cmd
}
