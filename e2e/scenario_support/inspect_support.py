"""Bounded Erlang inspection transport shared by isolated daemon scenarios."""

import json
import os
import re
import subprocess
import uuid
from pathlib import Path
from typing import Any

import subproc


def inspection_node(home: Path, pid: int) -> str:
    """Find the newest matching announcement, scanning backwards in bounded blocks."""
    pattern = re.compile(rf"inspect: node (albedo_{pid}@[^\s]+)")
    with (home / "daemon.log").open("rb") as log:
        end = log.seek(0, os.SEEK_END)
        suffix = b""
        while end:
            start = max(0, end - 65536)
            log.seek(start)
            block = log.read(end - start) + suffix
            # An announcement can straddle a block boundary, but is a short line.
            matches = pattern.findall(block.decode(errors="replace"))
            if matches:
                return matches[-1]
            suffix = block[:4096]
            end = start
    raise ValueError(
        f"daemon {pid} did not announce an inspection node; enable ALBEDO_INSPECT "
        "before boot"
    )


class Inspection:
    def __init__(self, app: Any, source: Path | None = None) -> None:
        self.app = app
        self.module = source.stem if source is not None else None
        if source is not None:
            result = subproc.run(
                ["erlc", "-Werror", "-o", str(app.root), str(source)],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if result.returncode != 0:
                raise AssertionError(
                    f"probe compilation failed: {source}\n"
                    f"{result.stdout}{result.stderr}"
                )

    def evaluate(self, expression: str, *, timeout: float = 40) -> str:
        app = self.app
        node = inspection_node(app.home, app.daemon._pid)
        cookie = (app.home / "inspect.cookie").read_text().strip()
        # The inspection daemon always runs locally; pin its short hostname to
        # loopback so DNS search domains (such as Tailscale MagicDNS) cannot
        # redirect Erlang distribution away from 127.0.0.1.
        host = node.rsplit("@", 1)[-1]
        prefix = (
            "inet_db:set_lookup([file, native]), "
            f"inet_db:add_host({{127, 0, 0, 1}}, [{json.dumps(host)}]), "
            f"Node = '{node}', "
            "Call = fun(Module, Function, Arguments) -> "
            f"case rpc:call(Node, Module, Function, Arguments, {int(timeout * 1000)}) "
            "of "
            "{badrpc, Reason} -> error({rpc_failed, Module, Function, Reason}); "
            "Value -> Value end end, "
        )
        if self.module is not None:
            beam = app.root / (self.module + ".beam")
            prefix += (
                f"{{ok, Binary}} = file:read_file({json.dumps(str(beam))}), "
                f"case Call(code, is_loaded, [{self.module}]) of "
                f"false -> {{module, {self.module}}} = Call(code, load_binary, "
                f'[{self.module}, "probe.erl", Binary]); '
                f"_ -> ok end, "
            )
        try:
            result = subproc.run(
                [
                    "erl",
                    "+S",
                    "2:2",
                    "-sname",
                    f"probe_{uuid.uuid4().hex}",
                    "-setcookie",
                    cookie,
                    "-noshell",
                    "-eval",
                    prefix + expression + ", halt().",
                ],
                cwd=app.root,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False,
            )
        except subprocess.TimeoutExpired as error:
            raise AssertionError(
                f"inspection of {node} timed out after {timeout}s"
            ) from error
        if result.returncode != 0:
            raise AssertionError(
                f"inspection of {node} failed:\n{result.stdout}{result.stderr}"
            )
        return result.stdout

    def call(self, function: str, arguments: str = "[]") -> str:
        if self.module is None:
            raise ValueError("calling a probe requires its source module")
        return self.evaluate(
            f"io:put_chars(Call({self.module}, {function}, {arguments}))"
        )

    def call_json(self, function: str, arguments: str = "[]") -> Any:
        output = self.call(function, arguments)
        try:
            return json.loads(output)
        except ValueError as error:
            raise AssertionError(
                f"{self.module}:{function} returned invalid JSON: {output}"
            ) from error
