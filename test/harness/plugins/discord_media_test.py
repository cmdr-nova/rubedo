"""The discord binding's fetch_media joins the host's pages in a real kernel.

The defects: a page loop that stops early, repeats an offset, or misses the
last page, and a host failure or a reply without bytes that does not raise
DiscordError.
"""

import base64
import sys
from collections.abc import Callable
from contextlib import closing
from pathlib import Path
from typing import cast

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from kernel_owner_support import HostError, Kernel

PAGE = 128
REF = "discord-media.one"


def kernel(host: Callable[[str, object], object]) -> closing[Kernel]:
    return closing(Kernel(modules=("discord",), host=host))


def test_fetch_media_joins_pages_of_a_large_attachment() -> None:
    payload = bytes(range(256)) * 2
    asked = []

    def host(method: str, args: object) -> object:
        assert method == "discord.fetch_media"
        fields = cast("dict[str, object]", args)
        assert fields["ref"] == REF
        offset = cast("int", fields["offset"])
        asked.append(offset)
        page = payload[offset : offset + PAGE]
        reply: dict[str, object] = {"data": base64.b64encode(page).decode()}
        if offset + len(page) < len(payload):
            reply["next_offset"] = offset + len(page)
        return reply

    with kernel(host) as running:
        done = running.execute(
            f"data = await discord.fetch_media({REF!r})\n"
            "from pathlib import Path\n"
            "Path('fetched.bin').write_bytes(data)\n"
            "print(len(data))"
        )
        assert done["status"] == "ok", done
        assert done["output"].strip() == str(len(payload))
        assert (Path(running.workspace) / "fetched.bin").read_bytes() == payload
    assert asked == list(range(0, len(payload), PAGE))


def test_a_host_failure_raises_discord_error() -> None:
    def host(method: str, args: object) -> object:
        raise HostError("invalid", "that discord file is bigger than 20 MiB")

    with kernel(host) as running:
        done = running.execute(
            "try:\n"
            f"    await discord.fetch_media({REF!r})\n"
            "except DiscordError as error:\n"
            "    print(error)"
        )
    assert done["status"] == "ok", done
    assert "bigger than 20 MiB" in done["output"]


def test_a_reply_without_bytes_raises_discord_error() -> None:
    with kernel(lambda method, args: {}) as running:
        done = running.execute(
            "try:\n"
            f"    await discord.fetch_media({REF!r})\n"
            "except DiscordError as error:\n"
            "    print(error)"
        )
    assert done["status"] == "ok", done
    assert "no media bytes" in done["output"]
