#!/usr/bin/env bash
# Full switchover drill between two isolated FYONA servers (owner 08-12g).
#
# Server A and server B are separate API processes, each with its OWN
# PostgreSQL cluster (unix socket only, separate folders), its own state
# folder and its own machine identity. Devices reach them only through a
# gateway the drill can point at A or B, cut, or make lose replies.
# Nothing here touches the QA service or its database.
set -euo pipefail
umask 077
export TMPDIR=/tmp/opencode
mkdir -p /tmp/opencode
work="$(cd "$(dirname "$0")/../.." && pwd)"
pg=/usr/lib/postgresql/18/bin
py=/root/fyona-erp/backend/.venv/bin/python
drill=$(mktemp -d /tmp/opencode/fyona-switchover-XXXXXXXX)
chmod 0711 "$drill"
stop_cluster() {
  if test -e "$drill/$1/data/postmaster.pid"; then
    runuser -u postgres -- "$pg/pg_ctl" -D "$drill/$1/data" -m fast -w stop >/dev/null 2>&1 || true
  fi
}
cleanup() {
  pkill -f "fyona-switchover-drill-server $drill" 2>/dev/null || true
  stop_cluster a; stop_cluster b
  if [[ -n "${DRILL_KEEP_LOGS:-}" ]]; then
    for s in a b; do cp "$drill/$s/api.log" "$DRILL_KEEP_LOGS/api-$s.log" 2>/dev/null || true; done
  fi
  [[ "$drill" == /tmp/opencode/fyona-switchover-* ]] && rm -rf -- "$drill"
}
trap cleanup EXIT
for s in a b; do
  mkdir -p "$drill/$s"
  chmod 0711 "$drill/$s"
  install -d -o postgres -g postgres -m 0700 "$drill/$s/data" "$drill/$s/socket"
  install -d -m 0700 "$drill/$s/state"
  head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$drill/$s/machine-id"
  runuser -u postgres -- "$pg/initdb" -D "$drill/$s/data" -U root --auth-local=trust --auth-host=reject > "$drill/$s/init.log" 2>&1
  runuser -u postgres -- "$pg/pg_ctl" -D "$drill/$s/data" -l "$drill/$s/data/server.log" \
    -o "-c listen_addresses='' -k $drill/$s/socket -c unix_socket_permissions=0700" -w start > "$drill/$s/start.log" 2>&1
done
"$pg/createdb" -h "$drill/a/socket" -U root fyona
cd "$work/backend"
env -i PATH="$PATH" HOME="$HOME" LANG=C.UTF-8 TMPDIR=/tmp/opencode PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$work/backend" FYONA_DRILL_DIR="$drill" FYONA_DRILL_PY="$py" FYONA_DRILL_PG="$pg" \
  "$py" -u "$work/tools/claude/fyona_switchover_drill.py" "$@"
