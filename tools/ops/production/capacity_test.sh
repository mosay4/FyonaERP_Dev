#!/usr/bin/env bash
# FYONA ERP — capacity and integrity test of the PRODUCTION machine, run ON
# the new server BEFORE it is opened to users (it is on hold, nobody is
# served). It starts its own isolated server, PostgreSQL and Redis in a
# private network namespace: it never touches the real service or its data.
#
#   tools/ops/production/capacity_test.sh [OUT_DIR]
#
# Each step: 100,000 registered accounts, N connected devices, a rising rate
# of financial operations, random disconnects and lost replies, one worker
# killed, one full restart, one undisturbed step and one overload step. A step PASSES only when
#   * no operation is lost, none is applied twice, sequence has no gap;
#   * every device's ledger equals the server's order;
#   * no operation is left waiting on the server at the end;
#   * in the undisturbed step, 95% of pushes answer within FYONA_CAP_P95_MS
#     (default 3000 ms).
# The last passing step is the PROVEN capacity. Nothing here is an estimate.
#
# Never run this after the server is opened to users.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; code="$(cd "$here/../../.." && pwd)"
out="${1:-$code/../verification/capacity-$(date +%Y%m%d)}"; mkdir -p "$out"
state="${FYONA_STATE_FILE:-/var/lib/private/fyona-directory-qa-enroll/run/write-freeze/write-freeze.json}"
if [[ "${FYONA_CAP_ALLOW_OPEN:-0}" != 1 ]]; then
  python3 - "$state" <<'PY' || { echo "refused: the real server on this machine is OPEN for users (or its state is unknown)."; exit 4; }
import json, sys, time
try:
    raw = json.load(open(sys.argv[1]))
except FileNotFoundError:
    sys.exit(1)
except Exception:
    sys.exit(0)
until = raw.get("until")
sys.exit(0 if raw.get("retired") is True or raw.get("hold") is True or (
    raw.get("frozen") is True and isinstance(until, (int, float)) and until > time.time()) else 1)
PY
fi
cores=$(nproc)
export FYONA_LOAD_CPU="${FYONA_LOAD_CPU:-$((cores * 100 - 100))%}"   # one core stays for the generator
export FYONA_GEN_CPU="${FYONA_GEN_CPU:-100%}" FYONA_LAB_MEM="${FYONA_LAB_MEM:-10G}"
export FYONA_QA_DB_POOL="${FYONA_QA_DB_POOL:-15}" FYONA_QA_DB_OVERFLOW="${FYONA_QA_DB_OVERFLOW:-10}"
export FYONA_QA_PG_SHARED_BUFFERS="${FYONA_QA_PG_SHARED_BUFFERS:-3GB}" FYONA_QA_PG_MAX_CONNECTIONS="${FYONA_QA_PG_MAX_CONNECTIONS:-160}"
export FAST_CLIENT=1
workers="${FYONA_CAP_WORKERS:-$((cores > 1 ? cores - 1 : 1))}"
p95_limit="${FYONA_CAP_P95_MS:-3000}"
# accounts-with-three-devices per step  → 1,002 · 2,001 · 4,002 · 6,000 · 8,001 devices
steps="${FYONA_CAP_STEPS:-334 667 1334 2000 2667}"
proven=0
for active in $steps; do
  name="$out/cap-100k-$((active * 3))"
  rate=$((active * 3 / 100)); ((rate < 5)) && rate=5      # ~1 operation per device every 100 s
  cfg=$(printf '{"registered":100000,"active":%d,"steps":[[%d,120],[%d,120],[%d,120],[%d,120]],"kill_worker":true,"restart_all":true}' \
        "$active" "$rate" "$rate" "$rate" "$((rate * 2))")
  echo "== $((active * 3)) connected devices, $rate then $((rate * 2)) operations/s"
  if ! STRESS_CFG="$cfg" timeout 3600 "$code/tools/loadtest/stress/run.sh" "$code" "$name.json" "$workers" 8000 >"$name.log" 2>&1; then
    echo "   run failed — see $name.log"; break
  fi
  if python3 - "$name.json" "$p95_limit" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); limit = float(sys.argv[2])
i, left = d["integrity"], d["server_left_for_test_ops"]
# Step 1 kills one worker and step 2 restarts the whole server on purpose
# (their delays are the outage itself); step 3 is the same rate undisturbed
# and is the one judged for speed; step 4 is deliberate overload.
p95 = d["steps"][2]["push_ms_p95"]
bad = [k for k in ("missing_ops", "extra_ops", "seq_mismatch", "seq_gaps_or_dupes",
                   "ledger_mismatch_devices", "price_conflicts_disagree") if i[k]]
bad += [k for k in ("inbox_rows", "ops_without_inbox") if left.get(k)]
print(f"   devices {i['devices']}  done/s {[s['ops_per_s_done'] for s in d['steps']]}  p95 ms {[round(s['push_ms_p95']) for s in d['steps']]}"
      f"  server errors {d['errors'].get('500', 0)}  integrity {'OK' if not bad else bad}")
sys.exit(0 if not bad and p95 <= limit else 1)
PY
  then proven=$((active * 3)); echo "   PASS"; else echo "   FAIL — stopping here"; break; fi
done
echo "PROVEN on this machine: $proven connected devices at once, with 100,000 registered accounts."
echo "results: $out"
