#!/usr/bin/env bash
# Deploys backend/gold as /opt/fyona-gold/releases/gold-<hash> and restarts
# fyona-gold.service (localhost :18995; read by the FYONA API /api/v1/gold).
# Venv: /opt/fyona-gold/venv (python 3.12 under /opt, readable by DynamicUser;
# pip install -r backend/gold/requirements.txt). Back up before running.
set -euo pipefail
cd "$(dirname "$0")/../.."
hash=$(find backend/gold -type f ! -path '*__pycache__*' -print0 | sort -z | xargs -0 sha1sum | sha1sum | cut -c1-8)
release=/opt/fyona-gold/releases/gold-$hash
mkdir -p "$release"
rsync -a --delete --exclude __pycache__ backend/gold "$release/"
install -m 0644 tools/gold/fyona-gold.service /etc/systemd/system/fyona-gold.service
install -m 0644 tools/gold/fyona-gold-publish.service /etc/systemd/system/fyona-gold-publish.service
install -m 0644 tools/gold/fyona-gold-publish.timer /etc/systemd/system/fyona-gold-publish.timer
ln -sfn "$release" /opt/fyona-gold/current
systemctl daemon-reload
systemctl enable fyona-gold.service >/dev/null
systemctl enable --now fyona-gold-publish.timer >/dev/null
systemctl restart fyona-gold.service
for _ in $(seq 1 30); do
  curl -fsS http://127.0.0.1:18995/v1/health >/dev/null 2>&1 && { echo "ready: $release"; exit 0; }
  sleep 1
done
echo "gold service did not answer /v1/health" >&2
exit 1
