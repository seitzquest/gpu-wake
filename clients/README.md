# Client helpers

Small, dependency-free helpers for apps and jobs on a gpu-wake host.

| Helper | For |
|---|---|
| `ReleaseGate` | Apps with a `release_path`: refuse a release while work is in flight and new work while a release runs. Both refusals map to HTTP 409, as the [release contract](../docs/integrating-apps.md#releasing-gpu-memory) expects. |
| `require_gpu_wait` (Python) | GPU batch jobs: fail fast when started without `gpu-wait`, instead of competing for VRAM. |

## Python

```bash
uv add "gpu-wake-client @ git+https://github.com/seitzquest/gpu-wake.git@<tag>#subdirectory=clients/python"
```

```python
from gpu_wake_client import Busy, ReleaseGate, require_gpu_wait

gate = ReleaseGate()

def submit(job):            # each request that uses the GPU
    with gate.admit():
        return run(job)

def release():              # your release_path handler: 200 on success, 409 on Busy
    return gate.release(unload_model, busy=lambda: queue_not_empty())

require_gpu_wait("eval")    # at the start of a batch job
```

When the unload runs on a worker thread, call `gate.begin_release(busy=...)` in the request
handler and `gate.end_release()` on the worker once it has finished.

`require_gpu_wait` does nothing inside `gpu-wait` (which sets `GPU_WAIT_HELD`), when
`GPU_WAIT_SKIP` is set, or on machines without `gpu-wait`. A long-running service that frees
the GPU through its release path calls `exempt_from_gpu_wait(reason)` at startup.

## TypeScript

Copy [`typescript/release-gate.ts`](typescript/release-gate.ts) into your app (Node 22+ runs it
directly) and keep the commit you copied from in its header.

```ts
import { ReleaseGate } from "./release-gate.ts";

const gate = new ReleaseGate({ busy: "Agent is busy. Stop the run first." });
await gate.admit(() => startRun());                 // per request
await gate.release(() => unloadModel(), isBusy);   // release_path handler
```

## Tests

```bash
make test   # includes both clients
```
