#!/bin/sh
# Daily FYONA server backup: finds the live database from its pid file.
set -eu
R=/var/lib/private/fyona-directory-qa-enroll/run
PID=$R/postgres/data/postmaster.pid
PORT=$(sed -n 4p $PID); SOCK=$(sed -n 5p $PID)
REL=$(systemctl cat fyona-directory-qa-enroll.service | grep -o "/opt/fyona-directory-qa/releases/[^/]*" | tail -1)
export PYTHONPATH=/opt/fyona-directory-qa/python/site-packages
exec nice -n 10 ionice -c3 /opt/fyona-directory-qa/python/python3 /opt/fyona-directory-qa/ops/server_db_backup.py \
  --socket "$SOCK" --port "$PORT" --secrets "$R" --pass-file /root/.config/fyona-erp/server-backup.pass \
  --out /var/backups/fyona --r2-env "$R/cloudflare.env" --backend "$REL/backend"
