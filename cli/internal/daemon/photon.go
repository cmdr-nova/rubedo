package daemon

import (
	"context"
	"io"
	"net/http"

	"albedo/cli/internal/daemon/protocol"
)

func GetPhotonStatus(ctx context.Context, conn *Connection) (protocol.PhotonStatus, error) {
	var status protocol.PhotonStatus
	err := executeRead(ctx, conn, operation{
		Name: "read Photon readiness", Policy: readRecovery,
		BuildRequest: func(base string, _ io.Reader) (*http.Request, error) {
			return protocol.NewGetPhotonStatusRequest(base)
		},
	}, func(data []byte) error { return decodeRequired(data, &status) })
	return status, err
}
