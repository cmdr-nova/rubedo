package daemon

import "context"

func (c *ChatClient) PutShellCommand(ctx context.Context, id, command string) (ShellCommand, error) {
	return PutShellCommand(ctx, c.conn, c.agentID, id, command)
}

func (c *ChatClient) GetShellCommand(ctx context.Context, id string) (ShellCommand, error) {
	return GetShellCommand(ctx, c.conn, c.agentID, id)
}

func (c *ChatClient) StopShellCommand(ctx context.Context, id string) (ShellCommand, error) {
	return StopShellCommand(ctx, c.conn, c.agentID, id)
}

func (c *ChatClient) GetShellCommandOutput(ctx context.Context, id string, offset int64, limit int) (ShellOutputPage, error) {
	return GetShellCommandOutput(ctx, c.conn, c.agentID, id, offset, limit)
}
