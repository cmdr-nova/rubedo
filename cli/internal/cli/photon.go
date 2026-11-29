package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"albedo/cli/internal/app"
	"albedo/cli/internal/config"
	"albedo/cli/internal/daemon"
	"github.com/spf13/cobra"
)

type photonPairing struct {
	Session        string `json:"session"`
	Recipient      string `json:"recipient"`
	AssignedNumber string `json:"assignedNumber"`
	OptedIn        bool   `json:"optedIn"`
}

func newPhoton(deps Dependencies) *cobra.Command {
	root := &cobra.Command{Use: "photon", Short: "pair iMessage with an Albedo session"}
	var phone, session, importFile string
	setup := &cobra.Command{Use: "setup", Short: "connect a Photon iMessage line", Args: cobra.NoArgs}
	setup.Flags().StringVar(&phone, "phone", "", "your iMessage phone number in E.164 form")
	setup.Flags().StringVar(&session, "session", "", "existing session ID or prefix. Without it, setup uses the saved session or starts a session in the current folder.")
	setup.Flags().StringVar(&importFile, "env-file", "", "reuse an existing line with Photon project credentials from a .env file")
	setup.RunE = func(cmd *cobra.Command, _ []string) error {
		return setupPhoton(cmd, deps, phone, session, importFile)
	}
	status := &cobra.Command{Use: "status", Short: "show the paired number and whether the daemon is receiving texts", Args: cobra.NoArgs, RunE: func(cmd *cobra.Command, _ []string) error {
		return printPhotonStatus(cmd, deps)
	}}
	root.AddCommand(setup, status)
	return root
}

func savedPhotonSession() (string, error) {
	data, err := os.ReadFile(filepath.Join(config.HomeDir(), "photon.json"))
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	var pair photonPairing
	if err = json.Unmarshal(data, &pair); err != nil {
		return "", fmt.Errorf("read saved Photon pairing: %w", err)
	}
	return pair.Session, nil
}

func setupPhoton(cmd *cobra.Command, deps Dependencies, phone, session, importFile string) error {
	if !regexp.MustCompile(`^\+[1-9][0-9]{7,14}$`).MatchString(phone) {
		return errors.New("--phone requires an international phone number, such as +15551234567")
	}
	helper, err := photonExecutable()
	if err != nil {
		return err
	}
	if session == "" {
		session, err = savedPhotonSession()
		if err != nil {
			return err
		}
	}
	prepared, err := deps.Application.PrepareOpen(cmd.Context(), app.OpenOptions{Workspace: deps.Workspace, SessionID: session, Fresh: session == ""})
	if err != nil {
		return err
	}
	id := prepared.Selected.ID
	args := []string{"setup", "--home", config.HomeDir(), "--session", id, "--phone", phone}
	if importFile != "" {
		args = append(args, "--env-file", importFile)
	}
	pair, err := runPhotonHelper(cmd, helper, args...)
	if err != nil {
		return err
	}
	if pair.Session != id || pair.Recipient != phone {
		return errors.New("the Photon service returned a different pairing than requested")
	}
	if err = enablePhoton(cmd.Context(), prepared); err != nil {
		return err
	}
	if pair.AssignedNumber == "" {
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "Pairing saved. Photon has not assigned a number yet. Run albedo photon status to check.")
		return err
	}
	fmt.Fprintf(cmd.OutOrStdout(), "iMessage line: %s\nSession: %s\n", pair.AssignedNumber, id)
	if !pair.OptedIn {
		_, err = fmt.Fprintf(cmd.OutOrStdout(), "To opt in, send one text to %s from %s. Run albedo photon status and wait for the ready state before your first question.\n", pair.AssignedNumber, phone)
		return err
	}
	if err = waitForPhoton(cmd.Context(), prepared.Connection, pair); err != nil {
		return err
	}
	_, err = fmt.Fprintf(cmd.OutOrStdout(), "Ready. Text %s from %s.\n", pair.AssignedNumber, phone)
	return err
}

func waitForPhoton(ctx context.Context, conn *daemon.Connection, pair photonPairing) error {
	// A saved pairing can still be connecting. Do not tell the person to
	// text the line until its initial replay checkpoint has committed.
	timeout, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	for {
		status, err := daemon.GetPhotonStatus(timeout, conn)
		if err != nil && !errors.Is(err, context.DeadlineExceeded) {
			return fmt.Errorf("checking the saved pairing: %w", err)
		}
		if err == nil && status.Ready && status.Session != nil && *status.Session == pair.Session {
			return nil
		}
		select {
		case <-timeout.Done():
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return errors.New("pairing saved; readiness is still unconfirmed. Run albedo photon status before texting")
		case <-ticker.C:
		}
	}
}

func printPhotonStatus(cmd *cobra.Command, deps Dependencies) error {
	helper, err := photonExecutable()
	if err != nil {
		return err
	}
	pair, err := runPhotonHelper(cmd, helper, "status", "--home", config.HomeDir())
	if err != nil {
		return err
	}
	fmt.Fprintf(cmd.OutOrStdout(), "iMessage line: %s\nPaired phone: %s\nSession: %s\n", pair.AssignedNumber, pair.Recipient, pair.Session)
	conn, err := deps.Application.Existing(cmd.Context())
	if err != nil {
		return err
	}
	if conn == nil {
		_, err = fmt.Fprintln(cmd.OutOrStdout(), "Daemon: not running")
		return err
	}
	live, err := daemon.GetPhotonStatus(cmd.Context(), conn)
	if err != nil {
		return err
	}
	state := "State: connecting"
	if !pair.OptedIn {
		state = "State: waiting for opt-in text"
	} else if live.Ready && live.Session != nil && *live.Session == pair.Session {
		state = "State: ready"
	}
	_, err = fmt.Fprintln(cmd.OutOrStdout(), state)
	return err
}

func photonExecutable() (string, error) {
	if self, err := os.Executable(); err == nil {
		sibling := filepath.Join(filepath.Dir(self), "albedo-photon")
		if resolved, err := exec.LookPath(sibling); err == nil {
			return resolved, nil
		}
	}
	path, err := exec.LookPath("albedo-photon")
	if err != nil {
		return "", errors.New("albedo-photon is missing; use the packaged CLI or put tools/photon on PATH after installing its dependencies")
	}
	return path, nil
}

func runPhotonHelper(cmd *cobra.Command, helper string, args ...string) (photonPairing, error) {
	child := exec.CommandContext(cmd.Context(), helper, args...)
	child.Stdin = cmd.InOrStdin()
	child.Stderr = cmd.ErrOrStderr()
	output, err := child.Output()
	if err != nil {
		return photonPairing{}, fmt.Errorf("running Photon %s: %w", args[0], err)
	}
	var pair photonPairing
	if err := json.Unmarshal(output, &pair); err != nil {
		return pair, errors.New("invalid response from Photon setup helper")
	}
	if strings.TrimSpace(pair.Session) == "" {
		return pair, errors.New("no saved Photon session; run albedo photon setup")
	}
	return pair, nil
}

func enablePhoton(ctx context.Context, prepared app.PreparedOpen) error {
	conn, id := prepared.Connection, prepared.Selected.ID
	settings := prepared.Settings
	var extensions []daemon.ExtensionSummary
	var err error
	if !settings.Extensions["photon"] {
		extensions, err = daemon.SelectExtension(ctx, conn, id, daemon.ExtensionSelectionRequest{Name: "photon", Scope: "global", ETag: settings.ETags["extensions"], Enabled: new(true)})
	} else {
		extensions, err = daemon.ListExtensions(ctx, conn, id)
	}
	if err != nil {
		return err
	}
	for _, ext := range extensions {
		if ext.Name != "photon" {
			continue
		}
		if ext.Quarantined != "" {
			return errors.New(ext.Quarantined)
		}
		if ext.Overridden && !ext.Enabled {
			if _, err = daemon.SelectExtension(ctx, conn, id, daemon.ExtensionSelectionRequest{Name: "photon", Scope: "session", ETag: ext.SessionETag, Enabled: new(true)}); err != nil {
				return err
			}
		}
		result, err := daemon.ReloadSession(ctx, conn, id, daemon.ReloadRequest{Target: "session"})
		if err != nil {
			return err
		}
		if result.Session == nil || result.Session.State != "applied" {
			return errors.New(result.Message())
		}
		return nil
	}
	return errors.New("the daemon does not have the Photon extension installed")
}
