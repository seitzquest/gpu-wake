import os
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

from gpu_wake_client import (
    SKIP_ENV,
    Busy,
    ReleaseGate,
    exempt_from_gpu_wait,
    require_gpu_wait,
)


class ReleaseGateTests(unittest.TestCase):
    def test_release_runs_unload_and_reopens(self):
        gate = ReleaseGate()
        self.assertEqual(gate.release(lambda: "freed"), "freed")
        self.assertFalse(gate.releasing)
        with gate.admit():
            pass

    def test_release_refused_while_work_is_admitted(self):
        gate = ReleaseGate(busy_message="busy")
        with gate.admit():
            with self.assertRaises(Busy) as caught:
                gate.release(lambda: None)
        self.assertEqual(str(caught.exception), "busy")
        self.assertEqual(caught.exception.status, 409)
        gate.release(lambda: None)  # admitted work finished: allowed again

    def test_release_refused_when_busy_and_reopens(self):
        gate = ReleaseGate()
        unloaded = []
        with self.assertRaises(Busy):
            gate.release(lambda: unloaded.append(1), busy=lambda: True)
        self.assertEqual(unloaded, [])
        self.assertFalse(gate.releasing)

    def test_work_refused_while_release_runs(self):
        gate = ReleaseGate(releasing_message="releasing")
        started, finish = threading.Event(), threading.Event()

        def unload():
            started.set()
            finish.wait(5)

        worker = threading.Thread(target=gate.release, args=(unload,))
        worker.start()
        started.wait(5)
        with self.assertRaises(Busy) as caught, gate.admit():
            pass
        self.assertEqual(str(caught.exception), "releasing")
        with self.assertRaises(Busy):
            gate.ensure_open()
        finish.set()
        worker.join(5)
        gate.ensure_open()

    def test_split_release_for_worker_threads(self):
        gate = ReleaseGate()
        with self.assertRaises(Busy):
            gate.begin_release(busy=True)
        gate.begin_release()
        with self.assertRaises(Busy):
            gate.begin_release()
        gate.end_release()
        self.assertFalse(gate.releasing)

    def test_unload_failure_reopens(self):
        gate = ReleaseGate()

        def fail():
            raise OSError("driver")

        with self.assertRaises(OSError):
            gate.release(fail)
        self.assertFalse(gate.releasing)


class RequireGpuWaitTests(unittest.TestCase):
    def setUp(self):
        self.bin = tempfile.TemporaryDirectory()
        self.addCleanup(self.bin.cleanup)
        tool = Path(self.bin.name) / "gpu-wait"
        tool.write_text("#!/bin/sh\n")
        tool.chmod(0o755)

    def env(self, **values):
        clean = {
            k: v for k, v in os.environ.items() if k not in {"GPU_WAIT_HELD", SKIP_ENV}
        }
        return mock.patch.dict(os.environ, {**clean, **values}, clear=True)

    def test_raises_on_a_gpu_wake_host_without_the_lock(self):
        with (
            self.env(PATH=self.bin.name),
            self.assertRaisesRegex(RuntimeError, "gpu-wait"),
        ):
            require_gpu_wait("eval")

    def test_passes_inside_gpu_wait(self):
        with self.env(PATH=self.bin.name, GPU_WAIT_HELD="/tmp/gpu.lock"):
            require_gpu_wait("eval")

    def test_passes_without_gpu_wait_installed(self):
        with self.env(PATH=tempfile.gettempdir()):
            require_gpu_wait("eval")

    def test_exemption(self):
        with self.env(PATH=self.bin.name):
            exempt_from_gpu_wait("service releases through release_path")
            require_gpu_wait("demo")


if __name__ == "__main__":
    unittest.main()
