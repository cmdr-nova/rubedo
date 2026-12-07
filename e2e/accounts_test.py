"""The model learns which provider accounts exist without holding a secret.

`commands.accounts()` reads creds.json through the daemon, and the kernel's
files tools refuse the file itself, so neither path puts a token in the
transcript. Both cross the kernel, the command bridge and the credential
store, so only a real daemon shows them.
"""

import json
import time
import unittest
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    cell_result,
    exclusive,
    latest_user,
    python,
    text,
)

SECRETS = ("fixture-access-secret", "fixture-refresh-secret")

CELLS = {
    "list accounts": "print(json.dumps(await commands.accounts()))",
    "read creds": (
        "import os\n"
        "home = os.environ['ALBEDO_HOME']\n"
        "os.symlink(f'{home}/creds.json', 'creds-link.json')\n"
        "for target in (f'{home}/creds.json', 'creds-link.json'):\n"
        "    try:\n"
        "        print(files.read(target))\n"
        "    except PermissionError as error:\n"
        "        print('refused', error)\n"
        "try:\n"
        "    print(await files.find('refresh', f'{home}/creds.json'))\n"
        "except PermissionError:\n"
        "    print('refused find')\n"
        "print('home search', await files.find('fixture-refresh', home, hidden=True))"
    ),
}


# exclusive: seeds global credentials
@exclusive
class AccountsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.results = []

        def script(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            if last.get("role") == "tool":
                self.results.append(cell_result(last["content"]))
                return text("noted")
            cell = CELLS.get(latest_user(request))
            return python(cell) if cell else text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.store_secrets(
                "accounts",
                {
                    "google-antigravity": [
                        {
                            "type": "oauth",
                            "access": SECRETS[0],
                            "refresh": SECRETS[1],
                            "expires": int(time.time() * 1000) + 3600000,
                            "projectId": "fixture-project",
                            "email": "antigravity@example.com",
                            "label": "work google",
                            "limitedMeters": {"claude": 1799999999000},
                        }
                    ]
                },
            )

        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def run_cell(self, prompt: str) -> str:
        session = self.app.session()
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        result = self.results[-1]
        self.assertEqual(result["status"], "ok", result["output"])
        return result["output"]

    def test_accounts_lists_the_account_and_no_secret(self) -> None:
        output = self.run_cell("list accounts")
        for secret in SECRETS:
            self.assertNotIn(secret, output)
        account: Any = next(
            (
                entry
                for entry in json.loads(output)
                if entry["provider"] == "antigravity"
            ),
            output,
        )
        self.assertEqual(account["label"], "work google")
        self.assertEqual(account["project"], "fixture-project")
        self.assertEqual(list(account["limited_meters"]), ["claude"])

    def test_files_tools_refuse_creds_json(self) -> None:
        output = self.run_cell("read creds")
        for secret in SECRETS:
            self.assertNotIn(secret, output)
        self.assertEqual(output.count("refused creds.json holds"), 2, output)
        self.assertIn("commands.accounts()", output)
        self.assertIn("refused find", output)
        self.assertIn("home search []", output)


if __name__ == "__main__":
    unittest.main()
