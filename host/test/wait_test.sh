#!/usr/bin/env bash
# Tests for gpu-wait (flock serialization, VRAM + RAM gating, status.json, status output).
# Usage: host/test/wait_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gw=$here/../bin/gpu-wait
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/state"

cat >"$tmp/bin/nvidia-smi" <<'EOF'
#!/bin/sh
case "$*" in
  *memory.total*)
    used_file="${FAKE_USED_FILE:-}"
    if [ -n "$used_file" ] && [ -r "$used_file" ]; then
      used=$(cat "$used_file")
    else
      used="${FAKE_USED_MIB:-0}"
    fi
    echo "24564, $used"
    ;;
  *query-compute-apps*)
    echo ""
    ;;
  *utilization.gpu*)
    echo "${FAKE_UTIL:-0}"
    ;;
esac
EOF
chmod +x "$tmp/bin/nvidia-smi"

export PATH="$tmp/bin:$PATH"
export GPU_WAKE_CONF="$tmp/empty.conf"
: >"$GPU_WAKE_CONF"
LOCK="$tmp/state/gpu.lock"

pass=0 fail=0
check() {
  local name=$1 expected=$2 actual=$3
  if [[ $expected == "$actual" ]]; then
    pass=$((pass + 1))
  else
    echo "FAIL: $name (expected=$expected actual=$actual)" >&2
    fail=$((fail + 1))
  fi
}

# 1. Immediate pass when VRAM & RAM suffice + command exit code propagation
printf 'MemTotal:       16000000 kB\nMemAvailable:   10240000 kB\n' >"$tmp/meminfo"
FAKE_USED_MIB=2000 MEMINFO_FILE="$tmp/meminfo" \
  "$gw" --lock "$LOCK" --need-mib 20000 --need-ram-mib 8000 --quiet -- sh -c 'exit 0'
check "immediate_pass" 0 $?

FAKE_USED_MIB=2000 MEMINFO_FILE="$tmp/meminfo" \
  "$gw" --lock "$LOCK" --need-mib 20000 --need-ram-mib 8000 --quiet -- sh -c 'exit 42'
check "exit_code_propagation" 42 $?

# 2. Timeout when VRAM insufficient
FAKE_USED_MIB=20000 MEMINFO_FILE="$tmp/meminfo" \
  "$gw" --lock "$LOCK" --need-mib 20000 --poll 1 --timeout 1 --quiet
check "vram_timeout" 124 $?

# 3. Timeout when RAM insufficient
printf 'MemTotal:       16000000 kB\nMemAvailable:    2048000 kB\n' >"$tmp/meminfo_low"
FAKE_USED_MIB=1000 MEMINFO_FILE="$tmp/meminfo_low" \
  "$gw" --lock "$LOCK" --need-mib 0 --need-ram-mib 4096 --poll 1 --timeout 1 --quiet
check "ram_timeout" 124 $?

# 4. Wait until VRAM frees up on next poll
echo 20000 >"$tmp/used_mib"
(sleep 1; echo 1000 >"$tmp/used_mib") &
bg=$!
FAKE_USED_FILE="$tmp/used_mib" MEMINFO_FILE="$tmp/meminfo" \
  "$gw" --lock "$LOCK" --need-mib 20000 --poll 1 --timeout 5 --quiet
check "wait_until_vram_free" 0 $?
wait "$bg"

# 5. --status-file reads gpu-guard status.json
printf '{"available":true,"available_mib":23000,"need_mib":22000,"free_mib":23000,"checked":%d}\n' "$(date +%s)" >"$tmp/status.json"
"$gw" --lock "$LOCK" --status-file "$tmp/status.json" --need-mib 22000 --quiet
check "status_file_pass" 0 $?

# 6. flock serialization between two jobs
order_file="$tmp/order"
FAKE_USED_MIB=1000 "$gw" --lock "$LOCK" --need-mib 0 --name job1 --quiet -- sh -c "sleep 1; echo first >>'$order_file'" &
p1=$!
sleep 0.2
FAKE_USED_MIB=1000 "$gw" --lock "$LOCK" --need-mib 0 --name job2 --quiet -- sh -c "echo second >>'$order_file'" &
p2=$!
wait "$p1" "$p2"
order=$(tr '\n' ',' <"$order_file")
check "flock_serialization" "first,second," "$order"

# 7. status output shows vram, ram, holder, queue
status_out=$(FAKE_USED_MIB=1000 MEMINFO_FILE="$tmp/meminfo" "$gw" status --lock "$LOCK" --need-mib 20000 --need-ram-mib 4096)
if echo "$status_out" | grep -q "vram: free=23564MiB releasable=0MiB"; then check "status_vram" 0 0; else check "status_vram" 0 1; fi
if echo "$status_out" | grep -q "ram: available=10000MiB"; then check "status_ram" 0 0; else check "status_ram" 0 1; fi

# 8. CMD learns that it holds the lock
# shellcheck disable=SC2016  # expanded by the inner shell, on purpose
held=$(FAKE_USED_MIB=1000 "$gw" --lock "$LOCK" --name envjob --quiet -- sh -c 'echo "$GPU_WAIT_HELD|$GPU_WAIT_NAME"')
check "cmd_env" "$LOCK|envjob" "$held"

# 9. A nested gpu-wait on the held lock runs directly instead of deadlocking
nested=$(FAKE_USED_MIB=1000 timeout 10 "$gw" --lock "$LOCK" --name outer --quiet -- \
  "$gw" --lock "$LOCK" --name inner --quiet -- echo nested-ok)
check "nested_reentrant" "nested-ok" "$nested"

# 10. Freeable (releasable) VRAM is not free: release it, or keep waiting.
# A fake curl logs each call and, for a "200" answer, frees the VRAM in the status file.
cat >"$tmp/bin/curl" <<'EOF2'
#!/bin/sh
echo "$*" >>"$FAKE_CURL_LOG"
code=${FAKE_CURL_CODE:-200}
case "$*" in *-w*) printf '%s' "$code" ;; esac
if [ "$code" = 200 ]; then
  printf '{"available":true,"available_mib":23000,"free_mib":23000,"checked":%d}\n' "$(date +%s)" >"$FAKE_STATUS"
  exit 0
fi
case "$*" in *-f*) exit 22 ;; esac
exit 0
EOF2
chmod +x "$tmp/bin/curl"
export FAKE_CURL_LOG="$tmp/curl.log" FAKE_STATUS="$tmp/rel.json"
held_status() {  # free_mib available_mib
  printf '{"available":true,"available_mib":%d,"free_mib":%d,"checked":%d}\n' "$2" "$1" "$(date +%s)" >"$FAKE_STATUS"
  : >"$FAKE_CURL_LOG"
}
calls() { grep -c "$1" "$FAKE_CURL_LOG"; }

held_status 3000 23000
GPU_WAIT_RELEASE_URLS="" GPU_WAIT_UNLOAD_URLS="" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --poll 1 --timeout 2 --quiet
check "releasable_is_not_free" 124 $?

printf 'GPU_CONTROL_TOKEN="tok123"\n' >"$tmp/control.env"
held_status 3000 23000
GPU_CONTROL_TOKEN_FILE="$tmp/control.env" GPU_WAIT_RELEASE_URLS="http://app/api/gpu/release" \
  GPU_WAIT_UNLOAD_URLS="http://swap/unload" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --poll 1 --timeout 10 --quiet
check "release_then_run" 0 $?
check "release_posts_with_token" 1 "$(grep -c 'X POST.*Bearer tok123.*app/api/gpu/release' "$FAKE_CURL_LOG")"
check "release_enough_skips_unload" 0 "$(calls swap/unload)"

held_status 3000 23000
FAKE_CURL_CODE=409 GPU_WAIT_RELEASE_URLS="http://app/api/gpu/release" GPU_WAIT_UNLOAD_URLS="" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --poll 1 --timeout 2 --quiet
check "release_refused_keeps_waiting" 124 $?

held_status 3000 23000
FAKE_UTIL=60 GPU_WAIT_RELEASE_URLS="" GPU_WAIT_UNLOAD_URLS="http://swap/unload" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --poll 1 --timeout 2 --quiet
check "busy_gpu_not_unloaded" "124 0" "$? $(calls swap/unload)"

held_status 3000 23000
FAKE_UTIL=0 GPU_WAIT_RELEASE_URLS="" GPU_WAIT_UNLOAD_URLS="http://swap/unload" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --poll 1 --timeout 10 --quiet
check "idle_gpu_unloaded" "0 1" "$? $(calls swap/unload)"

held_status 3000 15000   # another job holds the rest: releasing would not let us start
GPU_WAIT_RELEASE_URLS="http://app/api/gpu/release" GPU_WAIT_UNLOAD_URLS="http://swap/unload" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --poll 1 --timeout 2 --quiet
check "no_release_when_it_cannot_fit" "124 0" "$? $(grep -c . "$FAKE_CURL_LOG")"

held_status 3000 23000
GPU_WAIT_RELEASE_URLS="http://app/api/gpu/release" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --no-release --poll 1 --timeout 2 --quiet
check "no_release_flag" "124 0" "$? $(grep -c . "$FAKE_CURL_LOG")"

held_status 3000 23000   # RAM short: do not release VRAM for a job that cannot start anyway
MEMINFO_FILE="$tmp/meminfo_low" GPU_WAIT_RELEASE_URLS="http://app/api/gpu/release" \
  "$gw" --lock "$LOCK" --status-file "$FAKE_STATUS" --need-mib 20000 --need-ram-mib 4096 --poll 1 --timeout 2 --quiet
check "no_release_while_ram_short" "124 0" "$? $(grep -c . "$FAKE_CURL_LOG")"

echo "wait_test: ${pass} passed, ${fail} failed"
(( fail == 0 ))
