"""`record` reads a port, not anything `int` accepts.

The docstring says the answer is "the port and token of this home's daemon,
or why there are none". `daemon.json` is JSON, whose booleans are not
numbers, but `isinstance(True, int)` holds, so `{"port": true}` was accepted
as port `True` and handed to `http.client` as a host. e2e always writes a
real port, so the boolean slipped through.
"""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from albedo_transfer_relay import record  # noqa: E402


def write(home: Path, value: object) -> str:
    home.mkdir(exist_ok=True)
    Path(home, "daemon.json").write_text(json.dumps(value), encoding="utf-8")
    return str(home)


def test_a_saved_daemon_record_answers_its_port_and_token(tmp_path: Path) -> None:
    assert record(write(tmp_path, {"port": 4123, "token": "t"})) == (4123, "t")


def test_a_boolean_port_names_no_daemon(tmp_path: Path) -> None:
    home = write(tmp_path, {"port": True, "token": "t"})
    assert (
        record(home) == f"{Path(home) / 'daemon.json'} names no daemon port and token"
    )


def test_missing_fields_name_no_daemon(tmp_path: Path) -> None:
    message = "names no daemon port and token"
    assert message in record(write(tmp_path / "port", {"port": 4123}))
    assert message in record(write(tmp_path / "token", {"token": "t"}))
