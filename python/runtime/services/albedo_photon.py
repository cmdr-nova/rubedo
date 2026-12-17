"""Start Photon with its private dependencies on the daemon-owned helper port."""

import asyncio
import os
import sys
from pathlib import Path

if __name__ == "__main__":
    if private := os.environ.get("ALBEDO_PHOTON_DEPS"):
        sys.path.insert(0, private)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from photon.session import run

    try:
        asyncio.run(run())
    except Exception as error:  # noqa: BLE001 -- redact provider exceptions.
        # Provider diagnostics can contain message text or addresses.
        print("Photon connection failed:", type(error).__name__, file=sys.stderr)
        sys.exit(1)
