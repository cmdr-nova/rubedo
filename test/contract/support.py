"""Run one batch of cases through the other language's side of a contract.

A contract checks a wire format that two languages share: each side's encoder
against the other side's decoder (robot-docs/testing.md#cross-language-contracts).
Each side runs one long-lived peer process for a whole run and answers
batches over a pipe, so the cost is one process start per run and one round
trip per generated batch, also while a property library shrinks a failure.

A message either way is one JSON object behind a 4-byte big-endian length.
A request is ``{"contract", "op", "cases"}`` and the answer
``{"results": [...]}``, one result per case, or ``{"error": text}``.

The Gleam peer runs from compiled beams: those ``ALBEDO_CONTRACT_EBIN`` names,
as `test/contract/run.py` sets, or else what `test/beams.py` finds, which
builds the checkout first outside the gate, so a peer never runs stale code.
"""

import atexit
import contextlib
import functools
import json
import os
import struct
import subprocess
import sys
from collections.abc import Callable
from pathlib import Path
from typing import Any, BinaryIO

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "test"))
import beams
from beams import ROOT as ROOT


def write_message(stream: BinaryIO, message: object) -> None:
    data = json.dumps(message, separators=(",", ":")).encode()
    stream.write(struct.pack(">I", len(data)) + data)
    stream.flush()


def read_message(stream: BinaryIO) -> object:
    head = _read_exact(stream, 4)
    return json.loads(_read_exact(stream, struct.unpack(">I", head)[0]))


def _read_exact(stream: BinaryIO, size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        chunk = stream.read(size - len(data))
        if not chunk:
            raise EOFError("contract peer closed its pipe")
        data.extend(chunk)
    return bytes(data)


def shared[T](make: Callable[[contextlib.ExitStack], T]) -> Callable[[], T]:
    """The peers one test module's tests share: started by the first test that
    asks, with each close registered on the stack `make` receives, and closed
    when the test process exits. A peer's process start is most of a
    contract's cost, so it starts once per module, not once per test.
    """
    stack = contextlib.ExitStack()
    atexit.register(stack.close)

    @functools.cache
    def get() -> T:
        return make(stack)

    return get


def ebin_dirs() -> list[str]:
    """The beam directories the Gleam peer loads, built from this checkout."""
    given = os.environ.get("ALBEDO_CONTRACT_EBIN")
    return given.split(os.pathsep) if given else beams.ebins()


class GleamPeer:
    """The Gleam side of every contract, in one `erl` process."""

    def __init__(self) -> None:
        requests_in, self._requests = os.pipe()
        self._answers, answers_out = os.pipe()
        args = ["erl"]
        for directory in ebin_dirs():
            args += ["-pa", directory]
        args += ["-noshell", "-noinput", "-eval", "albedo@contract@runner:serve()"]
        env = dict(os.environ, ALBEDO_CONTRACT_FDS=f"{requests_in},{answers_out}")
        self._process = subprocess.Popen(  # noqa: S603
            args, pass_fds=(requests_in, answers_out), env=env
        )
        os.close(requests_in)
        os.close(answers_out)
        self._write = os.fdopen(self._requests, "wb")
        self._read = os.fdopen(self._answers, "rb")

    def call(self, contract: str, op: str, cases: list[object]) -> list[object]:
        write_message(self._write, {"contract": contract, "op": op, "cases": cases})
        answer = read_message(self._read)
        if not isinstance(answer, dict) or "results" not in answer:
            raise RuntimeError(f"Gleam peer failed: {answer!r}")
        results = answer["results"]
        assert isinstance(results, list) and len(results) == len(cases)
        return results

    def close(self) -> None:
        self._write.close()
        self._read.close()
        try:
            self._process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self._process.kill()
            self._process.wait()

    def __enter__(self) -> GleamPeer:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()


class LinePeer:
    """A long-lived process that answers one JSON batch per line.

    A peer that announces something first, such as which browsers it
    started, is read with `line` before the first `call`.
    """

    def __init__(self, args: list[str], cwd: Path, exit_seconds: float = 30) -> None:
        self._exit_seconds = exit_seconds
        self._process = subprocess.Popen(  # noqa: S603
            args, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        )

    def line(self) -> object:
        assert self._process.stdout is not None
        return json.loads(self._process.stdout.readline())

    def call(self, cases: list[dict[str, Any]]) -> list[Any]:
        assert self._process.stdin is not None
        self._process.stdin.write(json.dumps(cases) + "\n")
        self._process.stdin.flush()
        answer = self.line()
        assert isinstance(answer, list) and len(answer) == len(cases)
        return answer

    def close(self) -> None:
        """Closes the peer's input and waits for it to exit.

        A peer still running after `exit_seconds` is killed and reaped, and
        then fails the test that owns it: a peer that ignores its input
        closing would otherwise hang or leak in every run. Register each
        peer's close as its own cleanup, so one failure still closes the rest.
        """
        assert self._process.stdin is not None and self._process.stdout is not None
        self._process.stdin.close()
        try:
            self._process.wait(timeout=self._exit_seconds)
        except subprocess.TimeoutExpired:
            self._process.kill()
            self._process.wait()
            raise AssertionError(
                f"peer {self._process.args!r} did not exit within "
                f"{self._exit_seconds}s of its input closing"
            ) from None
        finally:
            self._process.stdout.close()
