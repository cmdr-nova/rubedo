"""A cell's output past the preview is spilled whole to a file, and a cell that
pushes the kernel past its memory cap is interrupted while the namespace lives on."""

import json
import os
import unittest

from harness import Albedo, Provider, exclusive, latest_user, python, text


LINES = 3000  # ~200 KiB, past the 64 KiB preview and the ascii shortcut

# Grows by 8 MiB every 50 ms until the cap stops it; the chunks stay in the
# namespace, so the kernel is still past the cap when the next cell starts.
HOG = (
    "import time\n"
    "chunks = []\n"
    "while True:\n"
    "    chunks.append(bytearray(8 * 1024 * 1024))\n"
    "    time.sleep(0.05)\n"
)


CAP = 96 * 1024 * 1024

# A file twice the cap, sparse so it costs nothing, read whole and in chunks.
BIG_READ = f"""
import os, tempfile
path = os.path.join(tempfile.mkdtemp(), "big.log")
with open(path, "wb") as f:
    f.truncate({2 * CAP})
for read in (lambda: open(path).read(), lambda: open(path, "rb").read(), lambda: open(path).readlines()):
    try:
        read()
    except MemoryError as error:
        print("refused:", error)
with open(path, "rb") as f:
    print("chunk", len(f.read(1 << 20)))
small = os.path.join(os.path.dirname(path), "small.txt")
with open(small, "w") as f:
    f.write("hello")
print("small", open(small).read())
"""

# A job and a subprocess a cell starts are not the kernel: the limit is not theirs.
CHILDREN = f"""
import subprocess, sys
code = "x = bytearray({4 * CAP}); x[::4096] = bytes(len(x[::4096])); print('child', len(x))"
print(subprocess.run([sys.executable, "-c", code], capture_output=True, text=True).stdout.strip())
job = await run(sys.executable, "-c", code)
print(job.tail().strip())
"""


# exclusive: the memory cap is daemon environment
@exclusive
class CellLimitsTests(unittest.TestCase):
    def setUp(self):
        self.results = []

        def script(request):
            last = request["messages"][-1]
            if last.get("role") == "tool":
                self.results.append(json.loads(last["content"]))
                return text("noted")
            user = latest_user(request)
            if "large spill" in user:
                return python("print('p' * 2097152 + 'the end', end='')")
            if "page spill" in user:
                return python(
                    f"id = {self.large_cell!r}\n"
                    "assert output.read(id, offset=1048576-2, limit=10) == 'p' * 10\n"
                    "assert output.read(id, offset=2097152, limit=65536) == 'the end'\n"
                    "assert output.read(id, offset=2097159, limit=65536) == ''\n"
                    "print('cell spill pages verified')"
                )
            if "read the spill" in user:
                return python(
                    f"print(files.read({self.spill!r}, start_line={LINES - 1}))"
                )
            if "spill" in user:
                return python(
                    f"for i in range({LINES}):\n"
                    "    print(f'line {i:05d} ' + 'x' * 60)\n"
                    "print('the last line')"
                )
            if "hog" in user:
                return python(HOG)
            if "allocate" in user:
                # Untouched zero pages: the sampled footprint never sees them.
                return python(f"x = bytearray({4 * CAP})")
            if "bigread" in user:
                return python(BIG_READ)
            if "children" in user:
                return python(CHILDREN)
            if "alive" in user:
                return python("print('alive', len(bytearray(1024)))")
            if "free" in user:
                return python("import gc\ndel chunks\ngc.collect()\nprint('freed')")
            return text("done")

        def prepare(app):
            app.env["ALBEDO_KERNEL_MEMORY_BYTES"] = str(CAP)

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def cell(self, prompt):
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session)
        return self.results[-1]

    def test_output_past_the_preview_is_spilled_whole(self):
        result = self.cell("spill")
        self.assertEqual(result["status"], "ok")
        self.assertTrue(result["truncated"])
        self.assertIn("line 00000", result["output"])
        self.assertNotIn("the last line", result["output"].split("[output was")[0])
        note = result["output"].rsplit("[output was", 1)[1]
        self.spill = note.split(" in ", 1)[1].split(":")[0]
        self.assertEqual(
            os.path.dirname(self.spill), str(self.app.home / "output"), self.spill
        )
        with open(self.spill, "rb") as spilled:
            content = spilled.read()
        self.assertTrue(content.startswith(b"line 00000 xxx"), content[:40])
        self.assertTrue(content.endswith(b"the last line\n"), content[-40:])
        self.assertTrue(
            note.startswith(f" {len(content)} bytes; all of it is in"), note
        )
        read = self.cell("read the spill")
        self.assertIn(f"line {LINES - 1:05d}", read["output"])
        self.assertIn("the last line", read["output"])

    def test_cell_output_pages_its_spill_past_the_memory_prefix(self):
        spilled = self.cell("large spill")
        self.assertEqual(spilled["status"], "ok", spilled)
        self.large_cell = spilled["cell_id"]
        result = self.cell("page spill")
        self.assertEqual(result["status"], "ok", result)
        self.assertIn("cell spill pages verified", result["output"])

    def test_a_cell_past_the_memory_cap_is_interrupted_and_the_namespace_kept(self):
        hog = self.cell("hog")
        self.assertEqual(hog["status"], "interrupted", hog)
        self.assertIn("kernel memory passed its cap", hog["output"])
        self.assertIn("cap 96 MiB", hog["output"])
        # Over the cap already, a cell that frees memory still runs.
        freed = self.cell("free")
        self.assertEqual(freed["status"], "ok", freed)
        self.assertEqual(freed["output"].strip(), "freed")
        # The memory really went: the next hog is stopped at the cap again.
        again = self.cell("hog")
        self.assertEqual(again["status"], "interrupted", again)
        self.assertIn("kernel memory passed its cap", again["output"])

    def test_one_allocation_past_the_cap_raises_and_the_kernel_keeps_answering(self):
        # A single allocation sails past the 100 ms sample; the limit stops it.
        failed = self.cell("allocate")
        self.assertEqual(failed["status"], "error", failed)
        self.assertIn("MemoryError", failed["output"])
        alive = self.cell("alive")
        self.assertEqual(alive["status"], "ok", alive)
        self.assertEqual(alive["output"].strip(), "alive 1024")

    def test_reading_a_file_past_the_cap_whole_is_refused_with_a_way_out(self):
        result = self.cell("bigread")
        self.assertEqual(result["status"], "ok", result)
        refusals = [
            line
            for line in result["output"].splitlines()
            if line.startswith("refused:")
        ]
        self.assertEqual(len(refusals), 3, result["output"])
        for line in refusals:
            self.assertIn("files.read", line)
            self.assertIn("192 MiB", line)
        self.assertIn("chunk 1048576", result["output"])
        self.assertIn("small hello", result["output"])

    def test_children_a_cell_starts_are_not_limited_like_the_kernel(self):
        result = self.cell("children")
        self.assertEqual(result["status"], "ok", result)
        self.assertEqual(result["output"].count("child 402653184"), 2, result["output"])
        again = self.cell("allocate")
        self.assertEqual(again["status"], "error", again)
        self.assertIn("MemoryError", again["output"])
