# Changelog

## v0.2.0 (2026-12-15)

- `gpu-wait`: queue batch jobs across repositories until enough VRAM and RAM are free. The
  command gets `GPU_WAIT_HELD` and `GPU_WAIT_NAME`; a nested `gpu-wait` on the held lock runs
  directly instead of deadlocking.
- `gpu-wait`: start jobs only on VRAM that is actually free. Memory of idle
  `STATUS_FREEABLE_UNITS` used to count as available although nothing freed it, so jobs could
  start and run out of memory next to a loaded model. Now a job that would fit after a release
  asks for one: `RELEASE_URLS` (release contract, 409 respected), then `UNLOAD_URLS` while the
  GPU is idle; `--no-release` opts out. `gpu-wait status` shows `free=` and `releasable=`.
- `clients/`: `ReleaseGate` (Python and TypeScript) for the release contract, and
  `require_gpu_wait` (Python) for batch jobs.
- `gpu-exclusive`: give the GPU back even when the script itself is killed. llama-swap sends
  SIGKILL to a model that takes over 10 seconds to stop; the demos then stayed stopped and paused
  for hours. Each run now leaves a record, and `gpu-guard` restores the services and lifts the
  pause when the run that wrote it is gone. This also covers a proxy that could not be reached.
- Proxy: a pause does not count while the host is asleep, so visitors can wake it.
- Troubleshooting: stuck pauses and batch jobs.

## v0.1.0 (2026-11-25)

First public release.

- `gpu-wake-proxy`: a wake-on-demand reverse proxy with a waiting page, streaming, shared wakes,
  explicit and any wake policies, per-IP and hourly wake limits, a persistent kill switch,
  pauses, GPU release calls and an admin status page.
- Host: idle suspend with logged reasons, `stay-awake`, `gpu-exclusive`, `gpu-guard`, a sleep
  hook that re-arms Wake-on-LAN, and the GPU power limit.
- Your own keep-awake checks in `/etc/gpu-wake/checks.d`, and `gpu-wake-idle --dry-run`.
- Scheduled jobs: systemd timers with `WakeSystem=true` are respected, before they fire and while
  their job runs.
- The host installer reports which app ports actually accept connections from the LAN.
- Neutral light and dark pages, themeable through `pages.style_url` and `pages.templates_dir`.
- Release archives for linux/arm64, linux/armv7 and linux/amd64.

### Upgrading from earlier, unreleased versions

- The config key `pc` is now `host`, `style_url` moved to `pages.style_url`, and
  `audience: tailnet` is now `audience: private`. The old names are still accepted.
- The host settings file is `/etc/gpu-wake/host.conf`; an existing `pc.conf` is still read.
  `LLAMA_SWAP_URL` became `UNLOAD_URLS`, `AGENT_NEED_MIB` became `STATUS_NEED_MIB`, and
  `PI_LAN_IP` and `PI_ONLY_PORTS` became `PROXY_LAN_IP` and `PROXY_ONLY_PORTS`. The old names
  still work.
- The scripts no longer carry defaults for particular apps. `GPU_GUARDS`, `EXCLUSIVE_UNITS` and
  `STATUS_FREEABLE_UNITS` must now be set in the settings file.
