"""The prompt-cache warmer: an idle session whose children or background jobs
still run re-sends its last request with a tiny output budget before the
provider cache would expire.

Catches: pings that rebuild the request instead of repeating the one the turn
sent (which would compact or summarize), ping request rows that do not carry
the turn's prefix identity, pings that commit or publish anything, warming
that never stops at its budget, warming that continues after the waking work
finished, a session let go cold while its job runs on a remote host its
kernel cannot list, warming kept up for a job that was started as a service,
a parent let go cold while its child sits between turns on a build of its
own, and a submit that cannot get through while a ping holds the session.
None of this is observable from the transcript alone; the provider and the
request rows are the witnesses.
"""

import json
import os
import sqlite3
from datetime import datetime
import threading
import time
import unittest

from harness import (
    LOOPBACK_REMOTE,
    Albedo,
    Provider,
    exclusive,
    operation_id,
    python,
    release_fifo,
    text,
)


# A warm ping repeats the turn's request with this output limit; turns now carry
# the model's own ceiling, so the limit itself tells a ping from a turn.
PING_TOKENS = 16


def milliseconds(timestamp):
    return round(
        datetime.fromisoformat(timestamp.replace("Z", "+00:00")).timestamp() * 1000
    )


# A prefix big enough to matter: 4096 cached tokens against the 1024 floor.
PARENT_USAGE = {
    "input_tokens": 6000,
    "output_tokens": 4,
    "input_tokens_details": {"cached_tokens": 4096},
}
CHILD_USAGE = {
    "input_tokens": 300,
    "output_tokens": 4,
    "input_tokens_details": {"cached_tokens": 100},
}

TASK = "hold the fort until released"
JOB_PROMPT = "wait for the job"
CHILD_JOB_TASK = "start the build and report back"


# A local cache-table override matching the fixture host: a short refresh TTL,
# bought at 1.0x and read at 0.3x, so pings come 2.7s apart and at most
# floor(1.0 / 0.3) - 1 = 2 of them pay for themselves. A tick later than the
# 2s jitter floor (the 0.3s margin is under the 5s landing time) is dropped.
TTL_SECONDS = 3
# Longer than a ping interval by more than a loaded machine's jitter: a ping
# that was due would have gone out within it.
QUIET_SECONDS = 2 * TTL_SECONDS
CACHE_TTL = {
    "version": 1,
    "entries": [
        {
            "id": "fixture",
            "match": {"host": "127.0.0.1"},
            "policy": "refresh",
            "clock": "request",
            "tiers": [{"seconds": TTL_SECONDS, "write": 1.0}],
            "read": 0.3,
            "evidence": "measured",
        }
    ],
}


# At TIME_SCALE=5, this leaves 20 real seconds for a slow daemon restart:
# pings are due after 18s and dropped after 20s. The ordinary 20s logical
# TTL would expire after only 4 real seconds. The 1s idle and unload sweeps
# run before the first ping. The budget is floor(1.0 / 0.1) - 1 = 9 pings.
RESTART_TTL = {
    **CACHE_TTL,
    "entries": [
        {
            **CACHE_TTL["entries"][0],
            "tiers": [{"seconds": 100, "write": 1.0}],
            "read": 0.1,
        }
    ],
}
# Past a restarted session's first ping, had there been one.
RESTART_QUIET_SECONDS = 100
TIME_SCALE = 5


def fast_seconds(seconds):
    return seconds / TIME_SCALE


def release(gate):
    wait_for(lambda: release_fifo(gate))


def wait_for(predicate, timeout=30):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("warming never arrived")


class WarmTest(unittest.TestCase):
    def setUp(self):
        # The child's turn blocks here until the test releases it, so the
        # parent sits idle on work that will wake it.
        self.gate = threading.Event()
        self.job_code = ""
        self.provider = Provider(self.reply)
        providers = {
            "orchestrator": {
                "baseUrl": self.provider.url + "/parent/v1",
                "apiKey": "key",
                "model": "fixture-model",
                "protocol": "responses",
            },
            "scout": {
                "baseUrl": self.provider.url + "/child/v1",
                "apiKey": "key",
                "model": "scout-model",
                "protocol": "responses",
            },
        }

        def prepare(app):
            app.env["ALBEDO_TEST_TIME_SCALE"] = "5"
            (app.home / "cache-ttl.json").write_text(json.dumps(CACHE_TTL))
            app.write_extensions(
                {"enabled": {"warm": True}, "warm": {"minCachedTokens": 1024}}
            )

        self.app = Albedo(
            self.provider, protocol="responses", providers=providers, prepare=prepare
        )
        self.app.__enter__()
        self.addCleanup(self.provider.close)
        self.addCleanup(self.app.__exit__, None, None, None)
        # A failed test must not leave the scout's request blocked.
        self.addCleanup(self.gate.set)

    def reply(self, request):
        sent = json.dumps(request)
        if TASK in sent:
            self.gate.wait(timeout=90)
            return text("scout finished", usage=CHILD_USAGE)
        if CHILD_JOB_TASK in sent:
            if "function_call_output" not in sent:
                return python(self.job_code)
            return text("build started", usage=CHILD_USAGE)
        if JOB_PROMPT in sent and "function_call_output" not in sent:
            return python(self.job_code)
        return text("orchestrator reply", usage=PARENT_USAGE)

    def api(self, path, body=None, method=None):
        with self.app.api(path, body, method=method) as response:
            return json.load(response)

    def requests(self, fragment):
        return [
            record["request"]
            for record in self.provider.requests
            if fragment in record["path"]
        ]

    def pings(self, session_requests):
        return [
            request
            for request in session_requests
            if request.get("max_output_tokens") == PING_TOKENS
        ]

    def rows(self, session):
        with self.app.api(f"/sessions/{session}/context?view=requests") as response:
            return json.load(response)["items"]

    def history(self, session):
        items, after = [], 0
        while True:
            with self.app.api(
                f"/sessions/{session}/history?after={after}&limit=100"
            ) as response:
                page = json.load(response)
            items.extend(page["items"])
            if page["newer"] is None:
                return items
            after = items[-1]["position"]

    def spawn(self, parent, task):
        """The parent's scout, started on `task`."""
        child = operation_id()
        self.app.api(
            f"/sessions/{child}",
            {
                "kind": "child",
                "parent_id": parent,
                "address": "scout",
                "name": "scout",
                "initial_input_id": operation_id(),
                "task": task,
                "model": "scout/scout-model",
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ).close()
        return child

    def swarm(self, parent=None):
        """A parent whose turn has run while its scout is still working."""
        parent = parent or self.app.session(name="warm test")
        child = self.spawn(parent, TASK)
        wait_for(lambda: self.requests("/child/") or None)
        self.app.prompt(parent, "run the swarm").close()
        self.app.idle(parent)
        return parent, child

    def job_gate(self, service, remote=False):
        """The fifo a job started by `self.job_code` runs until. A remote job
        runs on a loopback host: the parent's kernel cannot list it, only hear
        its remote kernel count it."""
        gate = self.app.workspace / "job-release"
        os.mkfifo(gate)
        program = f"open({str(gate)!r}, 'rb').read(1)"
        flag = ", service=True" if service else ""
        start = f"run(sys.executable, '-c', {program!r}{flag})"
        if remote:
            # The cell ends once the remote kernel has started the job.
            self.job_code = (
                LOOPBACK_REMOTE
                + f"""import asyncio, sys
job = rem.{start}
for _ in range(200):
    if job.id is not None:
        break
    await asyncio.sleep(0.05)
job.id"""
            )
        else:
            self.job_code = f"import sys\njob = {start}\njob.id"
        # A failed test must not leave the job blocked.
        self.addCleanup(release_fifo, gate)
        return gate

    def job(self, service, remote=False):
        """A parent whose turn started a job that runs until released, and
        then went idle waiting on it."""
        gate = self.job_gate(service, remote)
        parent = self.app.session(name="warm test")
        self.app.prompt(parent, JOB_PROMPT).close()
        self.app.idle(parent)
        return parent, gate

    def child_job(self):
        """A parent woken by its scout's report that a build it started is
        running, idle again with the scout idle between turns on that job."""
        gate = self.job_gate(service=False)
        parent = self.app.session(name="warm test")
        child = self.spawn(parent, CHILD_JOB_TASK)
        wait_for(lambda: self.requests("/parent/") or None)
        self.app.idle(child)
        self.app.idle(parent)
        return parent, child, gate

    def build_finished(self, gate):
        """Release the scout's build and wait for its end to wake the scout."""
        release(gate)
        wait_for(
            lambda: any(
                "job finished" in json.dumps(request)
                for request in self.requests("/child/")
            )
        )

    def turns(self, fragment):
        return [
            request
            for request in self.requests(fragment)
            if request.get("max_output_tokens") != PING_TOKENS
        ]

    def assert_no_pings(self, parent, child):
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.requests("/parent/")), 1)
        self.assertEqual([row["kind"] for row in self.rows(parent)], ["turn"])

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_the_warmer_is_off_when_disabled_globally(self):
        settings = json.loads((self.app.home / "extensions.json").read_text())
        settings["enabled"]["warm"] = False
        (self.app.home / "extensions.json").write_text(json.dumps(settings))
        self.assert_no_pings(*self.swarm())

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_session_that_disables_the_warmer_is_not_pinged(self):
        parent = self.app.session(name="warm test")
        with self.app.api(f"/sessions/{parent}?view=configuration") as response:
            json.load(response)
            revision = response.headers["ETag"]
        with self.app.api(
            f"/sessions/{parent}?view=configuration",
            {"selection": {"extensions": {"warm": False}}},
            method="PATCH",
            headers={"If-Match": revision},
        ) as response:
            self.assertFalse(
                json.load(response)["session"]["selection"]["effective"]["extensions"][
                    "warm"
                ]
            )
        self.assert_no_pings(*self.swarm(parent))

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_the_warmer_survives_a_kernel_restart_and_ends_when_disabled(self):
        # The warm worker is a BEAM process, so no pid records it; its
        # pings are the observable effect. A kernel restart drops the
        # kernel and keeps the composition, so pings must continue.
        # Disabling warm retires that composition, so they must stop
        # even though the child still runs.
        parent, child = self.swarm()
        wait_for(lambda: self.pings(self.requests("/parent/")) or None)

        self.api(f"/sessions/{parent}/kernel/restart", {})
        self.app.idle(parent)
        # A fresh turn after the restart gets a fresh warming budget, so
        # a ping repeating it proves the worker still runs; the spent
        # budget of the turn before the restart cannot mask its death.
        self.app.prompt(parent, "real work now").close()
        self.app.idle(parent)
        turn = self.turns("/parent/")[-1]
        wait_for(
            lambda: (
                [
                    ping
                    for ping in self.pings(self.requests("/parent/"))
                    if ping == {**turn, "max_output_tokens": PING_TOKENS}
                ]
                or None
            )
        )
        # A ping holds the session until its row is written, and a selection
        # change waits for an idle session; the turn's budget runs out after
        # two, so once both rows land no ping is in flight.
        self.settle_pings(parent, turn)

        with self.app.api(f"/sessions/{parent}?view=configuration") as response:
            json.load(response)
            revision = response.headers["ETag"]
        with self.app.api(
            f"/sessions/{parent}?view=configuration",
            {"selection": {"extensions": {"warm": False}}},
            method="PATCH",
            headers={"If-Match": revision},
        ) as response:
            self.assertFalse(
                json.load(response)["session"]["selection"]["effective"]["extensions"][
                    "warm"
                ]
            )
        self.api(f"/sessions/{parent}/reload", {"target": "session"})
        # The child still runs, so a fresh turn would be warmed again had the
        # worker outlived its composition.
        self.app.prompt(parent, "after disabling").close()
        self.app.idle(parent)
        turn = self.turns("/parent/")[-1]
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertNotIn(
            {**turn, "max_output_tokens": PING_TOKENS},
            self.pings(self.requests("/parent/")),
        )

    def settle_pings(self, parent, turn):
        """Wait until `turn` has had its two pings and every ping's request
        row is written, so none still holds the session."""
        ping = {**turn, "max_output_tokens": PING_TOKENS}

        def settled():
            pings = self.pings(self.requests("/parent/"))
            rows = self.rows(parent)
            background = [row for row in rows if row["kind"] == "background"]
            return pings.count(ping) == 2 and len(background) == len(pings)

        wait_for(settled)

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_pings_repeat_the_last_request_and_stop_at_the_budget(self):
        parent, child = self.swarm()
        before = self.history(parent)

        def two_pings():
            found = self.pings(self.requests("/parent/"))
            return found if len(found) == 2 else None

        pings = wait_for(two_pings)
        turn = self.requests("/parent/")[0]
        for ping in pings:
            # A ping is the turn's request as sent, with only the output
            # budget lowered — the Responses protocol's minimum.
            self.assertEqual(ping, {**turn, "max_output_tokens": PING_TOKENS})

        # The request rows carry the same prefix identity and cache marks as
        # the turn they repeat, and never a transcript row of their own. A
        # ping's row is written after its stream ends, so the provider can see
        # the second ping before the daemon records it.
        def settled_rows():
            rows = self.rows(parent)
            background = [row for row in rows if row["kind"] == "background"]
            return rows if len(background) == len(pings) else None

        rows = wait_for(settled_rows)
        self.assertEqual(
            [row["kind"] for row in rows], ["turn"] + ["background"] * len(pings)
        )
        head = rows[0]
        for row in rows[1:]:
            self.assertEqual(row["head_hash"], head["head_hash"])
            self.assertEqual(row["input_count"], head["input_count"])
            self.assertEqual(row["replaced_input_count"], head["replaced_input_count"])
            self.assertEqual(row["projection_hash"], head["projection_hash"])
            self.assertEqual(row["cache_marks"], head["cache_marks"])
            self.assertEqual(row["cached_tokens"]["observed"], 4096)
            self.assertEqual(row["transcript_positions"], [])
            self.assertEqual(row["outcome"], "completed")
            self.assertEqual(row["provider_profile"], "orchestrator")
            self.assertEqual(row["model"], "fixture-model")
        # A ping paid 4096 cached tokens: the hit the TTL model predicted.
        # Each ping is due an interval after the send before it, timed from
        # the moment the warmer sent it, which its request row stamps a little
        # later: rows apart from the turn's are bounded from the turn's.
        interval = TTL_SECONDS * 900 / TIME_SCALE
        self.assertGreaterEqual(
            milliseconds(rows[1]["started_at"]),
            milliseconds(rows[0]["started_at"]) + interval,
        )
        self.assertGreaterEqual(
            milliseconds(rows[2]["started_at"]),
            milliseconds(rows[0]["started_at"]) + 2 * interval,
        )

        # The transcript is untouched by warming.
        self.assertEqual(self.history(parent), before)

        # The budget is spent: no third ping past another interval.
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.pings(self.requests("/parent/"))), 2)

        # Once the scout finishes, nothing new is scheduled either.
        self.gate.set()
        self.app.idle(child)
        self.app.idle(parent)
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.pings(self.requests("/parent/"))), 2)
        # The scout's answer woke the parent with an ordinary turn.
        turns = self.turns("/parent/")
        self.assertEqual(len(turns), 2)
        self.assertIn("scout finished", json.dumps(turns[1]))

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_submit_during_warming_answers_and_warming_ends_with_the_children(self):
        parent, child = self.swarm()

        first = wait_for(lambda: self.pings(self.requests("/parent/")) or None)
        turn = self.requests("/parent/")[0]
        self.assertEqual(first[0], {**turn, "max_output_tokens": PING_TOKENS})

        # A real submit while warming gets through and is answered normally.
        self.app.prompt(parent, "real work now").close()
        self.app.idle(parent)
        self.assertIn(
            "orchestrator reply",
            [
                part["text"]
                for entry in self.history(parent)
                for part in entry["content"]
                if part["kind"] == "text"
            ],
        )

        # The work that kept the parent warm is done; warming ends with it.
        self.gate.set()
        self.app.idle(child)
        self.app.idle(parent)
        settled = len(self.pings(self.requests("/parent/")))
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.pings(self.requests("/parent/"))), settled)
        # Every ping that did go out repeated a turn's request, budget aside.
        turns = self.turns("/parent/")
        for ping in self.pings(self.requests("/parent/")):
            self.assertIn(
                ping,
                [{**repeated, "max_output_tokens": PING_TOKENS} for repeated in turns],
            )

    def assert_warm_until_the_job_ends(self, remote):
        parent, gate = self.job(service=False, remote=remote)
        pings = wait_for(lambda: self.pings(self.requests("/parent/")) or None)
        turn = self.turns("/parent/")[-1]
        self.assertEqual(pings[0], {**turn, "max_output_tokens": PING_TOKENS})

        # The job's end wakes the parent with an ordinary turn, and warming
        # ends with the work that kept it up.
        release(gate)
        wait_for(
            lambda: any(
                "background job finished" in json.dumps(request)
                for request in self.requests("/parent/")
            )
        )
        self.app.idle(parent)
        settled = len(self.pings(self.requests("/parent/")))
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.pings(self.requests("/parent/"))), settled)

    def assert_a_service_is_not_warmed_for(self, remote):
        parent, _ = self.job(service=True, remote=remote)
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.requests("/parent/")), 2)
        self.assertEqual([row["kind"] for row in self.rows(parent)], ["turn", "turn"])

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_running_job_keeps_the_cache_warm_until_it_finishes(self):
        self.assert_warm_until_the_job_ends(remote=False)

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_remote_job_keeps_the_cache_warm_until_it_finishes(self):
        self.assert_warm_until_the_job_ends(remote=True)

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_service_job_does_not_keep_the_cache_warm(self):
        self.assert_a_service_is_not_warmed_for(remote=False)

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_remote_service_job_does_not_keep_the_cache_warm(self):
        self.assert_a_service_is_not_warmed_for(remote=True)

    # exclusive: writes daemon-wide cache TTL and warmer settings
    @exclusive
    def test_a_child_waiting_on_its_job_keeps_the_parent_warm(self):
        parent, child, gate = self.child_job()
        # Neither session is in a turn, yet the scout's build will wake it,
        # and its report the parent.
        pings = wait_for(lambda: self.pings(self.requests("/parent/")) or None)
        turns = self.turns("/parent/")
        self.assertEqual(pings[0], {**turns[-1], "max_output_tokens": PING_TOKENS})

        # The build's end wakes the scout, and warming ends with the work that
        # kept it up.
        self.build_finished(gate)
        self.app.idle(child)
        self.app.idle(parent)
        settled = len(self.pings(self.requests("/parent/")))
        time.sleep(fast_seconds(QUIET_SECONDS))
        self.assertEqual(len(self.pings(self.requests("/parent/"))), settled)

    def restarted_pings(self, wait):
        """The parent's pings after a restart while it idles on `wait`: a
        job, a remote job, a service, a child, or a child idle on a job."""
        (self.app.home / "cache-ttl.json").write_text(json.dumps(RESTART_TTL))
        if wait == "child":
            parent, gate = self.swarm()
        elif wait == "child job":
            parent, _, gate = self.child_job()
        else:
            parent, gate = self.job(
                service=wait == "service", remote=wait == "remote job"
            )
        turn = self.turns("/parent/")[-1]
        self.app.restart()
        before = len(self.provider.requests)
        return (
            parent,
            gate,
            turn,
            lambda: self.pings(
                [
                    record["request"]
                    for record in self.provider.requests[before:]
                    if "/parent/" in record["path"]
                ]
            ),
        )

    def assert_a_restart_keeps_warming_for(self, wait):
        parent, gate, turn, pings = self.restarted_pings(wait)
        # The warmer's call lived in memory only; the restarted session
        # rebuilds it from the transcript, exactly as the turn sent it.
        ping = wait_for(pings)[0]
        self.assertEqual(ping, {**turn, "max_output_tokens": PING_TOKENS})
        # The provider answers before the ping's request row is written.
        rows = wait_for(
            lambda: (rows := self.rows(parent))[-1]["kind"] == "background" and rows
        )
        head = [row for row in rows if row["kind"] == "turn"][-1]
        self.assertEqual(rows[-1]["head_hash"], head["head_hash"])
        self.assertEqual(rows[-1]["input_count"], head["input_count"])

        release(gate)
        wait_for(
            lambda: any(
                "background job finished" in json.dumps(request)
                for request in self.requests("/parent/")
            )
        )
        self.app.idle(parent)

    # exclusive: writes daemon-wide cache TTL and warmer settings, restarts
    @exclusive
    def test_a_restart_keeps_warming_a_session_waiting_on_a_job(self):
        self.assert_a_restart_keeps_warming_for("job")

    # exclusive: writes daemon-wide cache TTL and warmer settings, restarts
    @exclusive
    def test_a_restart_keeps_warming_a_session_waiting_on_a_remote_job(self):
        # The reattached kernel's hello carries its remote jobs' count.
        self.assert_a_restart_keeps_warming_for("remote job")

    # exclusive: shortens the daemon's idle and unload limits, restarts
    @exclusive
    def test_a_parent_waiting_on_its_child_keeps_warming_once_released(self):
        (self.app.home / "cache-ttl.json").write_text(json.dumps(RESTART_TTL))
        self.app.restart(
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="5",
                ALBEDO_IDLE_SECONDS="1",
                ALBEDO_UNLOAD_SECONDS="1",
            )
        )
        parent, child = self.swarm()

        def released():
            with sqlite3.connect(self.app.home / "albedo.sqlite") as database:
                return not database.execute(
                    "SELECT pid FROM kernel_links WHERE session=?", (parent,)
                ).fetchone()

        # The kernel is released long before the first ping is due, and the
        # unload sweep would stop the session with its warmer.
        wait_for(released)
        self.assertEqual(self.pings(self.requests("/parent/")), [])
        wait_for(lambda: self.pings(self.requests("/parent/")), timeout=40)
        self.gate.set()
        self.app.idle(child)
        self.app.idle(parent)

    # exclusive: writes daemon-wide cache TTL and warmer settings, restarts
    @exclusive
    def test_a_restart_keeps_warming_a_parent_waiting_on_its_child(self):
        parent, child, turn, pings = self.restarted_pings("child")
        # The restart resumes the scout mid-turn, and its parent with it.
        self.assertEqual(wait_for(pings)[0], {**turn, "max_output_tokens": PING_TOKENS})
        self.gate.set()
        self.app.idle(child)
        self.app.idle(parent)

    # exclusive: writes daemon-wide cache TTL and warmer settings, restarts
    @exclusive
    def test_a_restart_keeps_warming_a_parent_whose_child_waits_on_a_job(self):
        parent, gate, turn, pings = self.restarted_pings("child job")
        # The scout's kernel comes back running its build, which brings back
        # the parent waiting on its report.
        self.assertEqual(wait_for(pings)[0], {**turn, "max_output_tokens": PING_TOKENS})
        self.build_finished(gate)
        self.app.idle(parent)

    # exclusive: writes daemon-wide cache TTL and warmer settings, restarts
    @exclusive
    def test_a_restart_does_not_warm_a_session_with_only_a_service(self):
        _, _, _, pings = self.restarted_pings("service")
        time.sleep(fast_seconds(RESTART_QUIET_SECONDS))
        self.assertEqual(pings(), [])
