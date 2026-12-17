"""Shared polling helpers for test suites."""

import time
from collections.abc import Callable
from typing import Any, Protocol


class MonotonicClock(Protocol):
    def monotonic(self) -> float: ...


class Deadline:
    """One time budget shared across all reads in an exchange."""

    def __init__(self, timeout: float, clock: MonotonicClock = time) -> None:
        self._clock = clock
        self._end = clock.monotonic() + timeout

    def remaining(self) -> float:
        return max(0.0, self._end - self._clock.monotonic())


class Stopwatch:
    """Measure elapsed time with an injectable monotonic clock."""

    def __init__(self, clock: MonotonicClock = time) -> None:
        self._clock = clock
        self._start = clock.monotonic()

    def elapsed(self) -> float:
        return self._clock.monotonic() - self._start

    def elapsed_ms(self) -> float:
        return self.elapsed() * 1000


def poll_until(
    condition: Callable[[], Any],
    timeout: float,
    *,
    interval: float = 0.05,
    clock: Any = time,
) -> Any:
    """Return the first truthy result of `condition`, or None after `timeout`."""
    deadline = Deadline(timeout, clock)
    while not (value := condition()):
        if not deadline.remaining():
            return None
        clock.sleep(interval)  # noqa: AL030 -- shared polling helper
    return value


def wait_until(
    condition: Callable[[], Any],
    timeout: float,
    message: str | Callable[[], str] = "condition not met",
    *,
    interval: float = 0.05,
    clock: Any = time,
) -> Any:
    """Return the first truthy result of `condition`, or fail after `timeout`."""
    value = poll_until(condition, timeout, interval=interval, clock=clock)
    if value:
        return value
    raise AssertionError(message() if callable(message) else message)
