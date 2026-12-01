#!/usr/bin/env python3
"""Emit a deterministic synthetic terminal workload for responsiveness runs.

The workload writes plain ASCII records only. It never starts a subprocess,
contacts a provider, reads terminal transcripts or uses the network.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import sys
import time
from typing import Callable, TextIO


MIN_LINES_PER_SECOND = 1
MAX_LINES_PER_SECOND = 100_000
MIN_SECONDS = 1
MAX_SECONDS = 3_600
MIN_COLUMNS = 24
MAX_COLUMNS = 512
MAX_RECORDS = 5_000_000
MARKER_PREFIX = "MH-P1-MARKER"
_ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789"


@dataclass(frozen=True)
class Workload:
    lines_per_second: int
    seconds: int
    columns: int

    @property
    def records(self) -> int:
        return self.lines_per_second * self.seconds


def _bounded_int(minimum: int, maximum: int, name: str) -> Callable[[str], int]:
    def parse(value: str) -> int:
        try:
            parsed = int(value)
        except ValueError as error:
            raise argparse.ArgumentTypeError(f"{name} must be an integer") from error
        if not minimum <= parsed <= maximum:
            raise argparse.ArgumentTypeError(
                f"{name} must be between {minimum} and {maximum}"
            )
        return parsed

    return parse


def parse_args(argv: list[str] | None = None) -> Workload:
    parser = argparse.ArgumentParser(
        description="Write a deterministic synthetic terminal workload.",
        allow_abbrev=False,
    )
    parser.add_argument(
        "--lines-per-second",
        required=True,
        type=_bounded_int(MIN_LINES_PER_SECOND, MAX_LINES_PER_SECOND, "lines per second"),
    )
    parser.add_argument(
        "--seconds",
        required=True,
        type=_bounded_int(MIN_SECONDS, MAX_SECONDS, "seconds"),
    )
    parser.add_argument(
        "--columns",
        required=True,
        type=_bounded_int(MIN_COLUMNS, MAX_COLUMNS, "columns"),
    )
    arguments = parser.parse_args(argv)
    if arguments.lines_per_second * arguments.seconds > MAX_RECORDS:
        parser.error(f"lines per second times seconds must not exceed {MAX_RECORDS}")
    return Workload(arguments.lines_per_second, arguments.seconds, arguments.columns)


def _visible_text(index: int, records: int, columns: int) -> str:
    if index == records - 1:
        return f"{MARKER_PREFIX} {records}"
    width = max(5, len(str(records)))
    offset = (index * 7) % len(_ALPHABET)
    payload = (_ALPHABET[offset:] + _ALPHABET[:offset]) * 4
    text = f"{index:0{width}d} {payload}"
    width = max(1, columns - 1)
    return text[:width].ljust(width)


def _record(index: int, records: int, columns: int) -> bytes:
    text = _visible_text(index, records, columns)
    # A changing SGR prefix exercises styled rows without changing visible width.
    if index % 10 == 0:
        color = 31 + (index // 10) % 7
        text = f"\x1b[{color}m{text}\x1b[0m"
    return (text + "\n").encode("ascii")


def stream(
    workload: Workload,
    write: Callable[[bytes], object],
    *,
    flush: Callable[[], object] | None = None,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], object] = time.sleep,
) -> None:
    """Write exactly ``workload.records`` paced records."""
    interval = 1.0 / workload.lines_per_second
    start = clock()
    for index in range(workload.records):
        remaining = start + index * interval - clock()
        if remaining > 0:
            sleep(remaining)
        write(_record(index, workload.records, workload.columns))
        if flush is not None:
            flush()


def main(argv: list[str] | None = None, stdout: TextIO | None = None) -> int:
    workload = parse_args(argv)
    output = stdout if stdout is not None else sys.stdout
    try:
        stream(workload, output.buffer.write, flush=output.buffer.flush)
    except BrokenPipeError:
        # A benchmark consumer such as `head` may close early; do not report a
        # traceback for an intentionally bounded reader.
        try:
            sys.stdout.close()
        except BrokenPipeError:
            pass
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
