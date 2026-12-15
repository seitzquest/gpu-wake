#!/usr/bin/env bash
# Tests for gpu-exclusive: the GPU is given back after a normal exit, a SIGTERM, and a SIGKILL of
# the script itself (through --recover, which gpu-guard calls). systemctl, curl and logger are fakes.
# Usage: host/test/exclusive_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
ge=$here/../bin/gpu-exclusive
tmp=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
calls=$tmp/calls
cat >"$tmp/bin/systemctl" <<EOF
#!/bin/sh
echo "systemctl \$*" >>"$calls"
EOF
cat >"$tmp/bin/curl" <<EOF
#!/bin/sh
[ -e "$tmp/proxy-down" ] && exit 7
for a in "\$@"; do case \$a in paused=*) echo "\$a" >>"$calls";; esac; done
EOF
printf '#!/bin/sh\n' >"$tmp/bin/logger"
printf '#!/bin/sh\ncase "$*" in *memory.total*) echo "24564, 0";; esac\n' >"$tmp/bin/nvidia-smi"
chmod +x "$tmp"/bin/*
export PATH="$tmp/bin:$PATH" GPU_WAKE_CONF="$tmp/host.conf" GPU_EXCLUSIVE_STATE="$tmp/state"
cat >"$GPU_WAKE_CONF" <<'EOF'
EXCLUSIVE_UNITS="demo"
PAUSE_URL="http://proxy.invalid"
PAUSE_UPSTREAMS="app"
EOF

pass=0 fail=0
check() {
  if [[ $2 == "$3" ]]; then pass=$((pass + 1))
  else echo "FAIL: $1 (expected=$2 actual=$3)" >&2; fail=$((fail + 1)); fi
}
called() { tr '\n' ';' <"$calls"; }
holds() { find "$tmp/state" -name '*.hold' | wc -l; }
until_true() { for _ in $(seq 50); do "$@" && return 0; sleep 0.1; done; return 1; }
# Started, and the command's pid is on record.
running() { awk '$3 > 0 { f = 1 } END { exit !f }' "$tmp"/state/*.hold 2>/dev/null; }
child_of() { awk '{ print $3 }' "$tmp/state/$1.hold"; }
gone() { ! kill -0 "$1" 2>/dev/null; }
taken="paused=true;systemctl --user stop demo;"
freed="systemctl --user start demo;paused=false;"
recovered="systemctl --user start --no-block demo;paused=false;"

# 1. Normal exit: services back, pause lifted, exit code kept, no record left.
: >"$calls"; "$ge" sh -c 'exit 3' 2>/dev/null
check exit_code 3 $?
check normal_calls "$taken$freed" "$(called)"
check normal_no_record 0 "$(holds)"

# 2. SIGTERM: the command is stopped and everything restored.
: >"$calls"; "$ge" sleep 60 2>/dev/null & pid=$!
until_true running; kill -TERM $pid; wait $pid
check term_calls "$taken$freed" "$(called)"
check term_no_record 0 "$(holds)"

# 3. --recover leaves a live run alone.
: >"$calls"; "$ge" sleep 60 2>/dev/null & pid=$!
until_true running; child=$(child_of $pid)
"$ge" --recover 2>/dev/null
check live_untouched "$taken" "$(called)"
check live_child 0 "$(kill -0 "$child"; echo $?)"

# 4. SIGKILL of the script: the leftover command is stopped first, then the GPU is given back.
kill -KILL $pid; wait $pid 2>/dev/null
"$ge" --recover 2>/dev/null
check killed_waits_for_command "$taken" "$(called)"
until_true gone "$child"; check killed_command_stopped 0 $?
"$ge" --recover 2>/dev/null
check killed_calls "$taken$recovered" "$(called)"
check killed_no_record 0 "$(holds)"
"$ge" --recover 2>/dev/null
check recover_once "$taken$recovered" "$(called)"

# 5. A leftover command that ignores SIGTERM is killed at the second call.
"$ge" bash -c 'trap "" TERM; while :; do sleep 0.2; done' 2>/dev/null & pid=$!
until_true running; child=$(child_of $pid); sleep 0.3
kill -KILL $pid; wait $pid 2>/dev/null
"$ge" --recover 2>/dev/null; sleep 0.3
check stubborn_survives_term 0 "$(kill -0 "$child"; echo $?)"
"$ge" --recover 2>/dev/null; until_true gone "$child"
check stubborn_killed 0 $?
"$ge" --recover 2>/dev/null
check stubborn_no_record 0 "$(holds)"

# 6. A newer run holds the GPU: the old record goes, the services stay stopped.
"$ge" sleep 0.1 2>/dev/null
echo "999999999 x:1 999999998 x:1" >"$tmp/state/999999999.hold"
"$ge" sleep 60 2>/dev/null & pid=$!
until_true test -e "$tmp/state/$pid.hold"; until_true running; : >"$calls"
"$ge" --recover 2>/dev/null
check newer_run_keeps_gpu "" "$(called)"
check newer_run_record 1 "$(holds)"
kill -TERM $pid; wait $pid

# 7. The proxy is unreachable at the end: the pause is lifted on a later call.
touch "$tmp/proxy-down"; "$ge" true 2>/dev/null
check proxy_down_record 1 "$(holds)"
"$ge" --recover 2>/dev/null
check proxy_down_keeps_record 1 "$(holds)"
rm "$tmp/proxy-down"; : >"$calls"; "$ge" --recover 2>/dev/null
check proxy_back_calls "$recovered" "$(called)"
check proxy_back_no_record 0 "$(holds)"

# 8. gpu-guard runs the recovery, also without any guards configured.
echo "999999999 x:1 0 " >"$tmp/state/999999999.hold"
: >"$calls"; "$here/../bin/gpu-guard" 2>/dev/null
check guard_recovers "$recovered" "$(called)"

echo "exclusive_test: $pass passed, $fail failed"
(( fail == 0 ))
