#!/usr/bin/env bash
# Relay load test in an ISOLATED network namespace (owner, 03-12): its own
# lab server, PostgreSQL and Redis, synthetic devices; nothing reaches the
# live QA/production service. CPU is capped so production keeps priority.
#   run.sh CODE_ROOT OUT.json [WORKERS] [CONCURRENCY]   (scenario from env STRESS_CFG, JSON)
set -euo pipefail
umask 077
export TMPDIR=/tmp/opencode; mkdir -p /tmp/opencode
# On a fresh machine the folder is created here under umask 077; the lab's
# PostgreSQL user must be able to pass through it.
chmod 755 /tmp/opencode 2>/dev/null || true
here="$(cd "$(dirname "$0")" && pwd)"
if [[ "${1:-}" != --isolated ]]; then
  # Never start on a short machine (production and other projects come first).
  avail=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
  (( avail >= ${FYONA_MIN_FREE_MB:-3000} )) || { echo "refused: only ${avail} MB available"; exit 3; }
  # The lab (server + PostgreSQL + Redis) in one cgroup; the load generator
  # gets its own below, so their CPU is measured apart.
  exec systemd-run --scope --quiet -p CPUQuota="${FYONA_LOAD_CPU:-100%}" -p MemoryMax="${FYONA_LAB_MEM:-2G}" \
    nice -n 10 unshare --net -- "$BASH" "$0" --isolated "$@"
fi
shift
ip link set lo up
code="$(realpath -e "$1")"; out=$2
export FYONA_QA_API_WORKERS="${3:-2}" FYONA_QA_API_CONCURRENCY="${4:-4000}"
export FYONA_QA_DB_POOL="${FYONA_QA_DB_POOL:-10}" FYONA_QA_DB_OVERFLOW="${FYONA_QA_DB_OVERFLOW:-10}"
export FYONA_QA_PG_SHARED_BUFFERS="${FYONA_QA_PG_SHARED_BUFFERS:-128MB}" FYONA_QA_PG_MAX_CONNECTIONS="${FYONA_QA_PG_MAX_CONNECTIONS:-100}"
ulimit -n 65536
# One synthetic account carries every device here: its per-user bucket is
# raised in the isolated lab only.
export FYONA_QA_RATE_LIMIT="${FYONA_QA_RATE_LIMIT:-1000000}"
py="${FYONA_PY:-/root/fyona-erp/backend/.venv/bin/python}"
run="$(mktemp -d /tmp/opencode/fyona-load.XXXXXXXX)"
FYONA_QA_REMOTE=0 FYONA_QA_SIGNUP=0 "$py" -B "$code/tools/run_directory_pilot_lab.py" "$run/lab" >"$run/lab.log" 2>&1 &
lab=$!
# Everything in this private network namespace belongs to this lab: uvicorn
# workers and PostgreSQL outlive their parent otherwise.
reap() { local me=$(readlink /proc/$$/ns/net) p
  for p in $(ls /proc | grep -E '^[0-9]+$'); do
    [[ $p != $$ && $(readlink /proc/$p/ns/net 2>/dev/null) == "$me" ]] && kill -KILL "$p" 2>/dev/null || true
  done; }
cleanup() { [[ -s "$run/lab/api.log" ]] && grep -E "Error|error|Traceback" "$run/lab/api.log" | grep -v "relay_wake" | tail -6 >"$out.errors" || true; kill -TERM "$lab" 2>/dev/null || true; wait "$lab" 2>/dev/null || true; reap; rm -rf -- "$run"; }
trap cleanup EXIT
for ((i=0; i<300; i++)); do
  [[ -f "$run/lab/ready" ]] && break
  kill -0 "$lab" 2>/dev/null || { tail -20 "$run/lab.log"; tail -30 "$run/lab/api.log" 2>/dev/null; exit 1; }
  sleep 0.5
done
[[ -f "$run/lab/ready" ]] || { echo "lab not ready"; tail -30 "$run/lab/api.log"; exit 1; }
sock=$(ls -td /tmp/opencode/fyona-directory-pg.* | head -1)
port=$(ls -a "$sock" | sed -n 's/^\.s\.PGSQL\.\([0-9]*\)$/\1/p' | head -1)
export LAB_CGROUP="/sys/fs/cgroup$(cut -d: -f3 /proc/$$/cgroup)"
FYONA_LAB_PID=$lab systemd-run --scope --quiet -p CPUQuota="${FYONA_GEN_CPU:-80%}" -p MemoryMax=1200M \
  nice -n 10 nsenter --net=/proc/$$/ns/net -- "$py" -B "$here/${STRESS_SCRIPT:-scenario.py}" http://127.0.0.1:18083/api/v1 "$run/lab/fixture.json" "$sock" "$port" "$out"
