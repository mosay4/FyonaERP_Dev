#!/usr/bin/env bash
# FYONA ERP — move the users' writer from the test server (this machine) to
# the production server, on the write-freeze contract v2. Run as root on the
# TEST server; it reaches production over SSH with the deploy key.
#
#   switch.sh status      both servers' write state and row counts (read-only)
#   switch.sh hold        test server stops taking writes (apps queue offline)
#   switch.sh sync        final backup here → rebuilt on production → compared
#   switch.sh open        test server retired, production opened with the proof
#   switch.sh forward     api.dssdfs.fun + the site checkout forward to production
#   switch.sh cancel      BEFORE "open" only: lift the hold here, nothing moved
#
# Two servers never take writes together: "open" works only with the instance
# id the test server reports as retired, and production refuses otherwise.
# Going back AFTER "open" is the same switch in reverse (production retired,
# its newer database rebuilt here) — never a bare reopening of this server.
set -euo pipefail
umask 077
PROD="${FYONA_PROD_SSH:-root@201.58.225.82}"
FWD="${FYONA_FORWARD_SSH:-root@187.77.84.224}"
KEY="${SSH_KEY:-/root/.ssh/fyona_prod_ed25519}"
SSHO=(-i "$KEY" -o BatchMode=yes)
here="$(cd "$(dirname "$0")" && pwd)"
RUN=/var/lib/private/fyona-directory-qa-enroll/run
ENVF=/etc/fyona-backup/users-server.env
UNIT=fyona-directory-qa-enroll.service
prod() { ssh "${SSHO[@]}" "$PROD" "$@"; }
say() { printf '\n== %s\n' "$*"; }

wf_here() { ( set -a; . "$ENVF"; set +a; python3 "$here/write_freeze.py" "$@" ); }
wf_prod() { prod "set -a; . $ENVF; set +a; python3 /opt/fyona-ops/write_freeze.py $(printf '%q ' "$@")"; }
field() { python3 -c 'import json,sys; print(json.loads(sys.stdin.read().split(" ",1)[1]).get(sys.argv[1]))' "$1"; }
counts_sql="select table_name || ' ' || (xpath('/row/c/text()', query_to_xml('select count(*) c from ' || quote_ident(table_name), false, true, '')))[1]::text from information_schema.tables where table_schema = 'public' and table_type = 'BASE TABLE' order by 1"
counts_cmd="P=$RUN/postgres/data/postmaster.pid; PGOPTIONS='-c default_transaction_read_only=on' /usr/lib/postgresql/18/bin/psql -h \$(sed -n 5p \$P) -p \$(sed -n 4p \$P) -U postgres -d directory_pilot -At -c \"$counts_sql\""
counts_here() { bash -c "$counts_cmd"; }
counts_prod() { prod "$counts_cmd"; }
write_probe() { curl -s -o /dev/null -w '%{http_code}' -X POST "$1/api/v1/business/relay/ops" -H 'content-type: application/json' -d '{}'; }

case "${1:?step}" in
status)
  echo "test server:  $(wf_here get)"
  echo "production:   $(wf_prod get)"
  a=$(counts_here | sha256sum | cut -c1-16); b=$(counts_prod | sha256sum | cut -c1-16)
  echo "row counts:   test $a · production $b · $([ "$a" = "$b" ] && echo identical || echo different)"
  ;;
hold)
  say "test server on hold (no expiry; apps keep working offline and queue)"
  wf_here post '{"frozen": true, "hold": true}'
  [ "$(wf_here get | field hold)" = True ]
  echo "a write here now answers: $(write_probe http://127.0.0.1:18085) (503 expected)"
  ;;
cancel)
  [ "$(wf_here get | field retired)" = False ] || { echo "this server is retired: use the reverse switch"; exit 1; }
  [ "$(wf_prod get | field frozen)" = True ] || { echo "production is OPEN: use the reverse switch"; exit 1; }
  wf_here post '{"frozen": false, "hold": false}'
  ;;
sync)
  [ "$(wf_here get | field hold)" = True ] || { echo "hold first"; exit 1; }
  say "final backup of the held test server"
  before=$(python3 -c 'import json;print(json.load(open("/var/lib/fyona-backup/users-server/last_backup.json")).get("run"))')
  systemd-run --wait --collect --quiet -p EnvironmentFile="$ENVF" /usr/bin/python3 /opt/fyona-backup/fyona_backup.py backup
  run=$(python3 -c 'import json;d=json.load(open("/var/lib/fyona-backup/users-server/last_backup.json"));assert d["ok"];print(d["run"])')
  [ "$run" != "$before" ] || { echo "no new backup was taken (another run active?)"; exit 1; }
  echo "backup run $run"
  counts_here > /root/fyona-switch-counts-test.txt
  say "files of the state folder (keys, uploads) → production"
  tar -C "$(dirname "$RUN")" -cf - --exclude='run/postgres' --exclude='*.log' --exclude='run/mailpit.sqlite*' \
      --exclude='run/ready' --exclude='run/.cache' --exclude='*.bak-*' --exclude='run/write-freeze' run \
    | prod "systemctl stop $UNIT; tar -C $(dirname "$RUN") -xpf - && echo files ok"
  say "database rebuilt on production from run $run"
  prod "set -e; cd $RUN/postgres; [ ! -d data ] || mv data data.before-sync-$run; rm -f db-initialized
        set -a; . $ENVF; set +a; export RESTORE_FROM_HOST=\$BACKUP_HOST
        python3 - <<EOF
import sys, json
sys.path.insert(0, '/opt/fyona-backup')
import fyona_backup as f
from pathlib import Path
f.STATE.mkdir(parents=True, exist_ok=True)
print(json.dumps(f.restore_database(Path('$RUN'), None, run='$run'), ensure_ascii=False))
EOF
        systemctl start fyona-qa-sara-egress.service $UNIT
        for i in \$(seq 1 60); do sleep 2; [ \"\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18085/api/v1/health/ready)\" = 200 ] && break; done
        curl -s http://127.0.0.1:18085/api/v1/health/ready | head -c 200; echo"
  say "compare every table"
  counts_prod > /root/fyona-switch-counts-prod.txt
  if diff /root/fyona-switch-counts-test.txt /root/fyona-switch-counts-prod.txt; then
    echo "identical: $(wc -l < /root/fyona-switch-counts-test.txt) tables"
    prod "rm -rf $RUN/postgres/data.before-sync-$run"
  else
    echo "DIFFERENT — production stays on hold; nothing was opened"; exit 1
  fi
  echo "production state: $(wf_prod get)"
  ;;
open)
  [ "$(wf_here get | field hold)" = True ] || { echo "hold + sync first"; exit 1; }
  cmp -s /root/fyona-switch-counts-test.txt /root/fyona-switch-counts-prod.txt || { echo "sync first"; exit 1; }
  [ "$(counts_here | sha256sum)" = "$(counts_prod | sha256sum)" ] || { echo "the servers differ: sync again"; exit 1; }
  say "test server retired (never writes again unless switched back)"
  wf_here post '{"frozen": true, "retired": true}'
  old=$(wf_here get | field instance)
  [ "$(wf_here get | field retired)" = True ]
  say "production opened with the proof (retired instance $old)"
  wf_prod post "{\"frozen\": false, \"hold\": false, \"retired_instance\": \"$old\"}"
  [ "$(wf_prod get | field frozen)" = False ]
  echo "a write here now answers:          $(write_probe http://127.0.0.1:18085) (503 expected)"
  echo "a write on production now answers: $(prod "curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:18085/api/v1/business/relay/ops -H 'content-type: application/json' -d '{}'") (not 503)"
  ;;
forward)
  [ "$(wf_prod get | field frozen)" = False ] || { echo "production is not open"; exit 1; }
  ts=$(date -u +%Y%m%d-%H%M%S)
  ssh "${SSHO[@]}" "$FWD" "set -e; V=/www/server/panel/vhost/nginx
    for f in \$V/api.dssdfs.fun.conf \$V/extension/erp.fyonacompany.com/fyona-pay-api.conf; do
      cp -p \$f /root/nginx-backup/\$(basename \$f).before-production-$ts
      sed -i 's#qa\\.fyonacompany\\.com:18443#api.fyonacompany.com#g; s#proxy_ssl_name qa\\.fyonacompany\\.com;#proxy_ssl_name api.fyonacompany.com;#; s#proxy_set_header Host qa\\.fyonacompany\\.com;#proxy_set_header Host api.fyonacompany.com;#' \$f
    done
    /www/server/nginx/sbin/nginx -c /www/server/nginx/conf/nginx.conf -t 2>&1 | tail -1
    /www/server/nginx/sbin/nginx -c /www/server/nginx/conf/nginx.conf -s reload
    echo \"forwards now point at production (previous files: /root/nginx-backup/*.before-production-$ts)\""
  curl -s -m 15 https://api.dssdfs.fun/api/v1/health | head -c 200; echo
  ;;
*) echo "unknown step"; exit 2 ;;
esac
