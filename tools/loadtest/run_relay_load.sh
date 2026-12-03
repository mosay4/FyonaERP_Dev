#!/usr/bin/env bash
# Relay load test in an ISOLATED network namespace (owner, 03-12): its own
# lab server, PostgreSQL and Redis, synthetic devices; nothing reaches the
# live QA/production service. CPU is capped so production keeps priority.
#   run_relay_load.sh CODE_ROOT ORGS PER_ORG SECONDS PUSH_RATE OUT.json [WORKERS] [CONCURRENCY]
set -euo pipefail
umask 077
export TMPDIR=/tmp/opencode; mkdir -p /tmp/opencode
here="$(cd "$(dirname "$0")" && pwd)"
if [[ "${1:-}" != --isolated ]]; then
  exec systemd-run --scope --quiet -p CPUQuota="${FYONA_LOAD_CPU:-110%}" -p MemoryMax=3G \
    nice -n 5 unshare --net -- "$BASH" "$0" --isolated "$@"
fi
shift
ip link set lo up
code="$(realpath -e "$1")"; orgs=$2; per=$3; secs=$4; rate=$5; out=$6
export FYONA_QA_API_WORKERS="${7:-1}" FYONA_QA_API_CONCURRENCY="${8:-40}"
export FYONA_QA_DB_POOL="${FYONA_QA_DB_POOL:-4}" FYONA_QA_DB_OVERFLOW="${FYONA_QA_DB_OVERFLOW:-4}"
ulimit -n 65536
# One synthetic account carries every device here: its per-user bucket is
# raised in the isolated lab only.
export FYONA_QA_RATE_LIMIT="${FYONA_QA_RATE_LIMIT:-1000000}"
py=/root/fyona-erp/backend/.venv/bin/python
run="$(mktemp -d /tmp/opencode/fyona-load.XXXXXXXX)"
FYONA_QA_REMOTE=0 FYONA_QA_SIGNUP=0 "$py" -B "$code/tools/run_directory_pilot_lab.py" "$run/lab" >"$run/lab.log" 2>&1 &
lab=$!
cleanup() { [[ -s "$run/lab/api.log" ]] && grep -E "Error|error|Traceback" "$run/lab/api.log" | grep -v "relay_wake" | tail -6 >"$out.errors" || true; kill -TERM "$lab" 2>/dev/null || true; wait "$lab" 2>/dev/null || true; rm -rf -- "$run"; }
trap cleanup EXIT
for ((i=0; i<300; i++)); do
  [[ -f "$run/lab/ready" ]] && break
  kill -0 "$lab" 2>/dev/null || { tail -20 "$run/lab.log"; tail -30 "$run/lab/api.log" 2>/dev/null; exit 1; }
  sleep 0.5
done
[[ -f "$run/lab/ready" ]] || { echo "lab not ready"; tail -30 "$run/lab/api.log"; exit 1; }
sock=$(ls -td /tmp/opencode/fyona-directory-pg.* | head -1)
port=$(ls -a "$sock" | sed -n 's/^\.s\.PGSQL\.\([0-9]*\)$/\1/p' | head -1)
FYONA_LAB_PID=$lab "$py" -B "$here/relay_load.py" http://127.0.0.1:18083/api/v1 "$run/lab/fixture.json" "$sock" "$port" \
  "$orgs" "$per" "$secs" "$rate" "$out"
