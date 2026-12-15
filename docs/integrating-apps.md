# Integrating apps

gpu-wake works with any HTTP app. Taking part in the contract below is optional, and each part
makes waking, sleeping and sharing the GPU smoother.

## Health: when to forward

Set `health` to a path that answers as soon as the app's HTTP server runs, even while models
are still loading. The proxy forwards once it gets any status below 500, or 503. Until then,
browsers stay on the waiting page and API clients wait.

If loading takes a while, answer 503 from a readiness path and let your own page say "loading
the model". The waiting page then hands over to your app early, and your app explains the rest
truthfully.

## Bind to the host's address, not to everything

The proxy reaches the app at `target`. Bind the app to the LAN or VPN address the proxy uses,
and use `PROXY_ONLY_PORTS` (with ufw) if other LAN devices should not reach it directly.

## Busy: keeping the host awake without a connection

Long jobs that hold no open connection and use little GPU (an agent waiting on a tool, a queue
worker between batches) can keep the host awake by answering a URL listed in `BUSY_URLS`:

```json
{"busy": true}
```

Anything else, including an error or a timeout after 3 s, counts as not busy.

For a command you start yourself, `stay-awake -- your command` holds a sleep inhibitor while it
runs.

## Your own checks

For anything else, drop an executable into `/etc/gpu-wake/checks.d/`. If it exits 0, the host
stays awake, and the first line it prints is logged as the reason. Any other exit code, or no
answer within 10 seconds, counts as idle. [examples/checks.d](../examples/checks.d) has two
examples: a running backup process and a Jellyfin stream.

```sh
#!/bin/sh
# /etc/gpu-wake/checks.d/game-server
pgrep -x minecraft >/dev/null && echo "minecraft server up"
```

Run `gpu-wake-idle --dry-run` to see what the next check would decide, without unloading or
suspending anything.

## Scheduled jobs

A system timer with `WakeSystem=true` wakes the host from suspend when it fires; systemd sets
the hardware alarm. gpu-wake does two things for such timers:

- it does not suspend the host when the timer fires within `SCHEDULE_GRACE_MINUTES` (default 10)
- it keeps the host awake while the service the timer started is active

```ini
# /etc/systemd/system/nightly-eval.timer
[Timer]
OnCalendar=*-*-* 03:00
WakeSystem=true
Persistent=true

[Install]
WantedBy=timers.target
```

After the job ends, the host suspends again after the usual `IDLE_MINUTES`. Check that your
firmware supports waking from the real-time clock: `/sys/class/rtc/rtc0/wakealarm` must exist.
Use a system timer (with `User=` in its service if needed): timers in a user's own systemd
instance usually lack the privilege to wake the system, and gpu-wake only looks at system timers.

## Releasing GPU memory

Set `release_path` on an upstream to let the admin status page, or `POST /release name=...`,
ask the app to free its GPU memory. The proxy sends:

```
POST <release_path>
Host: localhost
Content-Type: application/json
Authorization: Bearer <GPU_CONTROL_TOKEN>    (only when the token is set)

{}
```

Answer `200` when the memory is released; the next request may load it again. Answer `409`
with `{"error": "..."}` when the app is busy and refuses. Any other status is reported as a
failure. The call never wakes the host.

Before an idle suspend, `gpu-wake-idle` also requests each URL in `UNLOAD_URLS`. Without that,
the NVIDIA driver copies VRAM in use to disk during suspend, which makes suspending slower. For
llama-swap, the URL is its `/unload` endpoint.

[`clients/`](../clients/README.md) has a small `ReleaseGate` for Python and TypeScript that
implements this side of the contract: it refuses a release while work is in flight and new work
while a release runs, both as 409.

## Queueing batch jobs

`gpu-wait` runs batch jobs (evaluations, training, benchmarks) one at a time, across
repositories, and only once enough VRAM and RAM are free:

```bash
gpu-wait --need-mib 12000 --need-ram-mib 4096 --name eval -- python -m eval.run
gpu-wait status    # free VRAM, the job holding the lock, and the queue
```

A job starts only on VRAM that is actually free. Memory held by an idle service in
`STATUS_FREEABLE_UNITS` is only releasable: once a job holds the lock, would fit after a release
and has its RAM, `gpu-wait` asks for one (at most every `RELEASE_INTERVAL` seconds, default 120).
It first calls each `RELEASE_URLS` endpoint with the release contract below (a busy app answers
409 and keeps its memory), then each `UNLOAD_URLS` endpoint (llama-swap `/unload`, also derived
from `LLAMA_SWAP_URL`) while GPU utilisation is at most `GPU_UTIL_THRESHOLD`, so a model in the
middle of a request is not unloaded. Nothing is released while another job holds the memory a
release would not free. `--no-release` only waits. The bearer token comes from
`GPU_CONTROL_TOKEN` or the `GPU_CONTROL_TOKEN=` line of `GPU_CONTROL_TOKEN_FILE` (default
`~/.config/gpu-wake/control.env`, the file the apps read it from).

The command runs with `GPU_WAIT_HELD` set to the lock path and `GPU_WAIT_NAME` to its label. A
nested `gpu-wait` on the same lock runs its command directly instead of waiting for itself.
Python jobs can call `require_gpu_wait()` from [`clients/`](../clients/README.md) to fail fast
when someone starts them without `gpu-wait`.

## Giving one job the whole GPU

`gpu-exclusive` wraps a command that needs all of the GPU:

1. With `EXCLUSIVE_NEED_MIB` set, it checks first that the job would fit once the services in
   `EXCLUSIVE_UNITS` are stopped. If it would not (because something else holds the GPU), it
   exits with code 75 and changes nothing.
2. It pauses `PAUSE_UPSTREAMS` on the proxy, so visitors see "GPU in use", and stops
   `EXCLUSIVE_UNITS`.
3. When the command exits, it starts the services again and lifts the pause.

If `gpu-exclusive` itself is killed, step 3 falls to `gpu-guard`, which checks every 20 seconds:
it stops a command left running, starts the services and lifts the pause. This matters with
llama-swap, which sends SIGKILL when a model takes longer than 10 seconds to stop. Keep the
`gpu-guard` timer enabled even if you set no `GPU_GUARDS`.

As a llama-swap model command:

```yaml
models:
  "big-model":
    cmd: gpu-exclusive /usr/local/bin/llama-server --port ${PORT} -m /models/big.gguf
    env: ["EXCLUSIVE_NEED_MIB=22000"]
    ttl: 1200
```

`gpu-guard` covers jobs that were not started this way, such as a training run from a terminal.
Every 20 seconds it compares free VRAM (plus what each app already holds) with the app's need
from `GPU_GUARDS`, and pauses or releases its upstreams with 1 GiB of hysteresis.

## Themes

The waiting, busy, offline and status pages use a neutral built-in theme in light and dark.
There are two ways to make them match your site:

- **`pages.style_url`**: a stylesheet loaded after the theme. It can override the design tokens:

  ```css
  :root { --gw-accent: #0a7cff; --gw-font: "Inter", system-ui, sans-serif; --gw-radius: 2px; }
  ```

- **`pages.templates_dir`**: `*.html` files whose `{{define}}` blocks replace the built-in
  ones. The blocks are `theme` (the `--gw-*` tokens), `head`, `header` and `art` (the picture
  beside the message; `.Kind` is `waking`, `busy` or `offline`). For example, a file
  `mysite.html`:

  ```html
  {{define "header"}}<header class="gw-header"><a href="https://example.org/">example.org</a></header>{{end}}
  ```

The proxy reads the templates at startup, so restart it after changing them.
