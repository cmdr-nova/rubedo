"""Check a tool result's `structuredContent` against the tool's
`outputSchema` (server/tools#output-schema: "Clients SHOULD validate
structured results against this schema").

The check runs in a helper process (albedo_schema_check.py), started the
first time a result has a schema to be checked against and kept while the
kernel runs, so a slow or hostile schema never holds the kernel's event loop
and the kernel never loads jsonschema. `mcp.py` imports this module with the
first tool result it checks.
"""

import asyncio
import json
import sys
from pathlib import Path

import albedo_trace

HELPER = Path(__file__).resolve().parents[1] / "runtime/services/albedo_schema_check.py"
# The helper ends a check after 2 s; past this the helper itself is stuck,
# so it is stopped and the next check starts another.
ANSWER_SECONDS = 10.0
# The most bytes of structuredContent, as JSON, a check takes on; a larger
# one is not checked, so neither process copies it whole.
INSTANCE_BYTES = 1_048_576


class Helper:
    """The helper process and the lock that keeps one check in it at a time."""

    def __init__(self) -> None:
        self.process: asyncio.subprocess.Process | None = None
        self.lock = asyncio.Lock()
        # Every discarded helper has a strong reference until it is reaped.
        self.reaped: set[asyncio.Task[int]] = set()

    async def started(self) -> asyncio.subprocess.Process:
        if self.process is None or self.process.returncode is not None:
            with albedo_trace.unobserved():
                self.process = await asyncio.create_subprocess_exec(
                    sys.executable,
                    "-I",
                    str(HELPER),
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.DEVNULL,
                )
        return self.process

    def discard(self) -> None:
        """Kill the helper, whose next answer may belong to an abandoned
        request, and reap it in the background; the next check starts
        another."""
        process, self.process = self.process, None
        if process is None:
            return
        if process.returncode is None:
            process.kill()
        task = asyncio.create_task(process.wait())
        self.reaped.add(task)
        task.add_done_callback(self.reaped.discard)

    async def close(self) -> None:
        """Kill the helper and wait until it is reaped."""
        self.discard()
        while self.reaped:
            await asyncio.gather(*tuple(self.reaped))

    async def check(
        self, schema: object, instance: str
    ) -> tuple[bool | None, str | None]:
        """`instance`, JSON text, checked against `schema` in the helper."""
        request = f'{{"schema": {json.dumps(schema)}, "instance": {instance}}}\n'
        async with self.lock:
            try:
                return await self._ask(request)
            except (OSError, TimeoutError, ValueError) as error:
                self.discard()
                reason = str(error) or type(error).__name__
                return None, f"the result could not be checked: {reason}"
            except BaseException:
                self.discard()
                raise

    async def _ask(self, request: str) -> tuple[bool | None, str | None]:
        """The helper's answer to one request line."""
        process = await self.started()
        assert process.stdin is not None and process.stdout is not None
        process.stdin.write(request.encode())
        await process.stdin.drain()
        line = await asyncio.wait_for(process.stdout.readline(), ANSWER_SECONDS)
        if not line:
            raise OSError("the schema checker exited")
        answer = json.loads(line)
        return answer["valid"], answer["error"]


_HELPER = Helper()


async def close() -> None:
    """Stop the helper at kernel shutdown, so none outlives the kernel."""
    await _HELPER.close()


async def checked(
    result: dict[str, object], schema: object, *, legacy: bool = False
) -> dict[str, object]:
    """`result` as the server sent it, with `structuredContentValid` (True,
    False, or None when it was not checked) and `structuredContentError` (why
    it is not True, or None). `legacy` says the server speaks 2025-11-25 or
    earlier, where structuredContent is a JSON object."""
    valid, error = await _verdict(result, schema, legacy=legacy)
    return {
        **result,
        "structuredContentValid": valid,
        "structuredContentError": error,
    }


async def _verdict(
    result: dict[str, object], schema: object, *, legacy: bool
) -> tuple[bool | None, str | None]:
    if result.get("isError") is True:
        return (
            None,
            None if schema is None else "not checked: the tool reported an error",
        )
    if legacy and not isinstance(result.get("structuredContent", {}), dict):
        # 2025-11-25 server/tools#structured-content: "Structured content is
        # returned as a JSON object in the `structuredContent` field".
        return False, (
            "a server speaking 2025-11-25 or earlier must return "
            "structuredContent as a JSON object"
        )
    if schema is None:
        return None, None
    if "structuredContent" not in result:
        # Servers MUST provide structured results that conform to the schema
        # (server/tools#output-schema).
        return False, "the tool has an outputSchema but returned no structuredContent"
    # ASCII, so its length is its size in bytes.
    instance = json.dumps(result["structuredContent"])
    if len(instance) > INSTANCE_BYTES:
        return None, "the structuredContent is over 1 MiB of JSON and is not checked"
    return await _HELPER.check(schema, instance)
