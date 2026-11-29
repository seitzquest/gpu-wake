"""Helpers for apps and jobs that share a GPU through gpu-wake.

- ``ReleaseGate`` implements the app side of the release contract in
  docs/integrating-apps.md: refuse a release while work is in flight, and refuse new work
  while a release runs. Both refusals raise ``Busy``; answer it with HTTP 409.
- ``require_gpu_wait`` makes a GPU batch job fail fast when it was started without gpu-wait.

The module has no dependencies outside the standard library.
"""

from __future__ import annotations

import os
import shutil
import threading
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from typing import TypeVar

__all__ = [
    "SKIP_ENV",
    "Busy",
    "ReleaseGate",
    "exempt_from_gpu_wait",
    "holds_gpu_lock",
    "require_gpu_wait",
]

T = TypeVar("T")

SKIP_ENV = "GPU_WAIT_SKIP"


class Busy(Exception):
    """The request conflicts with a release or with work in flight. Answer HTTP 409."""

    status = 409


class ReleaseGate:
    """Coordinate GPU releases with the work an app admits. Thread-safe."""

    def __init__(
        self,
        releasing_message: str = "GPU is being released. Try again shortly.",
        busy_message: str = "Busy. Wait for the current work to finish first.",
    ) -> None:
        self.releasing_message = releasing_message
        self.busy_message = busy_message
        self._lock = threading.Lock()
        self._releasing = False
        self._admitted = 0

    @property
    def releasing(self) -> bool:
        return self._releasing

    def ensure_open(self) -> None:
        """Raise ``Busy`` while a release runs. For apps that track work in flight themselves."""
        if self._releasing:
            raise Busy(self.releasing_message)

    @contextmanager
    def admit(self) -> Iterator[None]:
        """Admit one piece of work; a release is refused until the block exits."""
        with self._lock:
            if self._releasing:
                raise Busy(self.releasing_message)
            self._admitted += 1
        try:
            yield
        finally:
            with self._lock:
                self._admitted -= 1

    def begin_release(self, busy: bool = False) -> None:
        """Start a release, or raise ``Busy`` when work is in flight. Pair with ``end_release``.

        Use this pair when the unload runs elsewhere, for example on a GPU worker thread."""
        with self._lock:
            if self._releasing or self._admitted or busy:
                raise Busy(self.busy_message)
            self._releasing = True

    def end_release(self) -> None:
        with self._lock:
            self._releasing = False

    def release(
        self, unload: Callable[[], T], busy: Callable[[], bool] = lambda: False
    ) -> T:
        """Run ``unload`` with new work refused. ``busy`` is checked once admission is closed."""
        self.begin_release()
        try:
            if busy():
                raise Busy(self.busy_message)
            return unload()
        finally:
            self.end_release()


def holds_gpu_lock() -> bool:
    """True inside a command started by ``gpu-wait``."""
    return bool(os.environ.get("GPU_WAIT_HELD"))


def exempt_from_gpu_wait(reason: str) -> None:
    """Mark this process (and its children) as exempt, e.g. a long-running service that frees
    the GPU through its release_path instead of holding the gpu-wait lock."""
    os.environ[SKIP_ENV] = reason


def require_gpu_wait(job: str) -> None:
    """Raise ``RuntimeError`` when a GPU job runs on a gpu-wake host without the gpu-wait lock.

    Does nothing inside gpu-wait, when ``GPU_WAIT_SKIP`` is set, or on machines without
    gpu-wait on the PATH (laptops, CI)."""
    if holds_gpu_lock() or os.environ.get(SKIP_ENV) or shutil.which("gpu-wait") is None:
        return
    raise RuntimeError(
        f"{job} uses the shared GPU but was not started under gpu-wait. Run it as\n"
        f"  gpu-wait --need-mib <MiB> --name <job> -- <command>\n"
        f"or set {SKIP_ENV}=<reason> to bypass the check."
    )
