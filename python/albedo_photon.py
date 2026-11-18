"""Start the packaged Photon transport on the daemon-owned helper port."""

import os


if __name__ == "__main__":
    # grpc-js loads its root bundle before constructing the SDK client.
    os.environ["GRPC_DEFAULT_SSL_ROOTS_FILE_PATH"] = os.environ["SSL_CERT_FILE"]
    os.execvp("albedo-photon", ["albedo-photon"])
