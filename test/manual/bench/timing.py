"""Sampling, gesture pacing and latency summaries for the manual benchmarks."""

import asyncio
import math
import statistics
import time
from collections.abc import Awaitable, Callable, Sequence
from typing import Any, Protocol

from wait import MonotonicClock, Stopwatch


class SleepClock(MonotonicClock, Protocol):
    def sleep(self, seconds: float, /) -> None: ...


class WallClock(Protocol):
    def time_ns(self) -> int: ...


class AsyncSleeper(Protocol):
    def sleep(self, delay: float, /) -> Awaitable[Any]: ...


def measure_seconds[T](
    action: Callable[[], T],
    *,
    clock: MonotonicClock = time,
) -> tuple[T, float]:
    timer = Stopwatch(clock)
    result = action()
    return result, timer.elapsed()


def wait_window(duration: float, *, clock: SleepClock = time) -> None:
    """Wait through a configured benchmark sampling or settle window."""
    if duration > 0:
        clock.sleep(duration)


async def await_window(
    duration: float,
    *,
    clock: MonotonicClock = time,
    sleeper: AsyncSleeper = asyncio,
) -> float:
    """Wait through an async sampling or settle window and return elapsed seconds."""
    started = clock.monotonic()
    if duration > 0:
        await sleeper.sleep(duration)
    return clock.monotonic() - started


class GesturePacer:
    """Schedule timed multi-step input gestures and dwell windows.

    Uses an injectable monotonic clock and async sleeper so pointer, wheel,
    and touch gestures preserve realistic cadence in browser runs while
    remaining deterministic under a fake clock.
    """

    def __init__(
        self,
        *,
        clock: MonotonicClock = time,
        sleeper: AsyncSleeper = asyncio,
    ) -> None:
        self._clock = clock
        self._sleeper = sleeper

    async def dwell(self, duration: float) -> float:
        """Hold the current input state for `duration` seconds; return elapsed."""
        return await await_window(duration, clock=self._clock, sleeper=self._sleeper)

    async def glide(
        self,
        start: tuple[float, float],
        end: tuple[float, float],
        *,
        steps: int,
        step_interval: float,
        emit: Callable[[float, float], Awaitable[None]],
    ) -> tuple[float, float]:
        """Emit `steps` interpolated points from `start` to `end` on a fixed cadence."""
        if steps < 1:
            raise ValueError("steps must be at least 1")
        x0, y0 = start
        x1, y1 = end
        started = self._clock.monotonic()
        for step in range(1, steps + 1):
            fraction = step / steps
            await emit(x0 + (x1 - x0) * fraction, y0 + (y1 - y0) * fraction)
            if step_interval > 0:
                remaining = started + step * step_interval - self._clock.monotonic()
                if remaining > 0:
                    await self._sleeper.sleep(remaining)
        return end


def sample_for(
    duration: float,
    interval: float,
    sample: Callable[[], None],
    *,
    clock: SleepClock = time,
) -> None:
    """Invoke `sample` every `interval` seconds across a `duration`-second window."""
    deadline = clock.monotonic() + duration
    while True:
        sample()
        remaining = deadline - clock.monotonic()
        if remaining <= 0:
            return
        clock.sleep(min(interval, remaining))


class StreamPacer:
    """Pace async streaming deltas at a target rate and stamp send times."""

    def __init__(
        self,
        rate: float,
        phase_fraction: float = 0.0,
        *,
        clock: MonotonicClock = time,
        wall: WallClock = time,
        sleeper: AsyncSleeper = asyncio,
    ) -> None:
        self._interval = 1.0 / rate if rate > 0 else 0.0
        self._clock = clock
        self._wall = wall
        self._sleeper = sleeper
        self._started = clock.monotonic() + phase_fraction * self._interval
        self._sent = 0

    async def pace_and_stamp(self) -> int:
        if self._interval:
            delay = (
                self._started + self._sent * self._interval - self._clock.monotonic()
            )
            if delay > 0:
                await self._sleeper.sleep(delay)
        self._sent += 1
        return self._wall.time_ns()


def latency_summary(values: Sequence[float]) -> dict[str, Any]:
    """Summarize millisecond samples with median, p95, and raw values."""
    ordered = sorted(values)
    return {
        "samples": len(ordered),
        "median_ms": statistics.median(ordered),
        "p95_ms": ordered[int((len(ordered) - 1) * 0.95)],
        "raw_ms": list(values),
    }


def percentile(ordered: Sequence[float], fraction: float) -> float:
    """Return the ceiling-indexed percentile from an already-sorted sequence."""
    return ordered[math.ceil(len(ordered) * fraction) - 1]
