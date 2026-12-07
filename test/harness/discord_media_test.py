"""The discord binding's fetch_media joins the host's pages in a real kernel.

The defects: a page loop that stops early, repeats an offset, or misses the
last page, and a host failure or a reply without bytes that does not raise
DiscordError.
"""

import base64
import sys
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import cast

sys.path.insert(0, str(Path(__file__).resolve().parent))
from kernel_owner_support import HostError, Kernel

PAGE = 128
REF = "discord-media.one"


class DiscordMediaTest(unittest.TestCase):
    def kernel(self, host: Callable[[str, object], object]) -> Kernel:
        kernel = Kernel(modules=("discord",), host=host)
        self.addCleanup(kernel.close)
        return kernel

    def test_fetch_media_joins_pages_of_a_large_attachment(self) -> None:
        payload = bytes(range(256)) * 2
        asked = []

        def host(method: str, args: object) -> object:
            self.assertEqual(method, "discord.fetch_media")
            fields = cast("dict[str, object]", args)
            self.assertEqual(fields["ref"], REF)
            offset = cast("int", fields["offset"])
            asked.append(offset)
            page = payload[offset : offset + PAGE]
            reply: dict[str, object] = {"data": base64.b64encode(page).decode()}
            if offset + len(page) < len(payload):
                reply["next_offset"] = offset + len(page)
            return reply

        kernel = self.kernel(host)
        done = kernel.execute(
            f"data = await discord.fetch_media({REF!r})\n"
            "from pathlib import Path\n"
            "Path('fetched.bin').write_bytes(data)\n"
            "print(len(data))"
        )
        self.assertEqual(done["status"], "ok", done)
        self.assertEqual(done["output"].strip(), str(len(payload)))
        self.assertEqual((Path(kernel.workspace) / "fetched.bin").read_bytes(), payload)
        self.assertEqual(asked, list(range(0, len(payload), PAGE)))

    def test_a_host_failure_raises_discord_error(self) -> None:
        def host(method: str, args: object) -> object:
            raise HostError("invalid", "that discord file is bigger than 20 MiB")

        done = self.kernel(host).execute(
            "try:\n"
            f"    await discord.fetch_media({REF!r})\n"
            "except DiscordError as error:\n"
            "    print(error)"
        )
        self.assertEqual(done["status"], "ok", done)
        self.assertIn("bigger than 20 MiB", done["output"])

    def test_a_reply_without_bytes_raises_discord_error(self) -> None:
        done = self.kernel(lambda method, args: {}).execute(
            "try:\n"
            f"    await discord.fetch_media({REF!r})\n"
            "except DiscordError as error:\n"
            "    print(error)"
        )
        self.assertEqual(done["status"], "ok", done)
        self.assertIn("no media bytes", done["output"])


if __name__ == "__main__":
    unittest.main()
