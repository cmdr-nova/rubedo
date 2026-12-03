"""Start the packaged Photon transport on the daemon-owned helper port."""

import os

if __name__ == "__main__":
    # grpc-js loads its root bundle before constructing the SDK client.
    if cert_file := os.environ.get("SSL_CERT_FILE"):
        os.environ["GRPC_DEFAULT_SSL_ROOTS_FILE_PATH"] = cert_file
    os.execvp("albedo-photon", ["albedo-photon"])
