"""Shared polling helpers for test suites."""

import time
from collections.abc import Callable
from typing import Any


def poll_until(
    condition: Callable[[], Any],
    timeout: float,
    *,
    interval: float = 0.05,
    clock: Any = time,
) -> Any:
    """Return the first truthy result of `condition`, or None after `timeout`."""
    deadline = clock.monotonic() + timeout
    while not (value := condition()):
        if clock.monotonic() >= deadline:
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
