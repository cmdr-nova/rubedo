package daemon

import (
	"context"
	"io"
	"net/http"

	"albedo/cli/internal/daemon/protocol"
)

// DirenvFolder is a workspace's .envrc and what the person chose for it.
type DirenvFolder struct {
	Workspace string
	Envrc     string // empty when there is none
	Choice    string // "load", "ignore", or empty before a choice
	Ask       bool   // nothing chosen yet, or the file changed since it was allowed
}

// Direnv reads the workspace's .envrc. A daemon without the direnv extension
// answers 404.
func (c *ChatClient) Direnv(ctx context.Context, workspace string) (DirenvFolder, error) {
	params := protocol.GetDirenvFolderParams{Workspace: workspace}
	var folder DirenvFolder
	err := executeRead(ctx, c.conn, operation{Name: "read direnv folder", BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
		return protocol.NewGetDirenvFolderRequest(base, &params)
	}, Policy: readRecovery}, func(data []byte) error {
		var err error
		folder, err = direnvFolder(data, workspace)
		return err
	})
	return folder, err
}

// ChooseDirenv records "load" or "ignore" for the workspace; "load" lets
// direnv trust the file as it is now.
func (c *ChatClient) ChooseDirenv(ctx context.Context, workspace, choice string) (DirenvFolder, error) {
	params := protocol.PutDirenvFolderParams{Workspace: workspace}
	headers := http.Header{}
	headers.Set("Content-Type", "application/json")
	var folder DirenvFolder
	err := executeMutation(ctx, c.conn, operation{Name: "choose direnv folder", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewPutDirenvFolderRequestWithBody(base, &params, "application/json", body)
	}, Headers: headers, Body: protocol.DirenvChoice{Choice: choice}, Policy: noRecovery}, []int{http.StatusOK}, func(data []byte, _ int) error {
		var err error
		folder, err = direnvFolder(data, workspace)
		return err
	})
	return folder, err
}

func direnvFolder(data []byte, workspace string) (DirenvFolder, error) {
	var w protocol.DirenvFolder
	if err := decodeRequired(data, &w); err != nil {
		return DirenvFolder{}, err
	}
	if w.Workspace != workspace || w.Ask && w.Envrc == nil {
		return DirenvFolder{}, fieldError("direnv folder")
	}
	return DirenvFolder{Workspace: w.Workspace, Envrc: value(w.Envrc), Choice: value(w.Choice), Ask: w.Ask}, nil
}
