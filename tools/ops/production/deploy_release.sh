#!/usr/bin/env bash
# Move ONE release that is already running on the test server to the users
# production server (KVM 4). Run from the test/development server.
#
#   deploy_release.sh <release-name>      e.g. business-6193-relay.a302f00d
#
# What it guarantees:
#   * only a release that is live on the test server right now can be moved
#     (the exact files that were tested — nothing is built on production);
#   * the commit it was made from is on GitHub main and its CI run succeeded;
#   * a fresh production backup is taken first;
#   * production keeps its own keys, database and Python packages;
#   * if the new release is not ready in 4 minutes the previous one is
#     restored automatically.
set -euo pipefail
umask 077
name=${1:?release name}
host=${FYONA_PROD_HOST:-201.58.225.82}
key=${FYONA_PROD_KEY:-$HOME/.ssh/fyona_prod_ed25519}
base=/opt/fyona-directory-qa
drop=/etc/systemd/system/fyona-directory-qa-enroll.service.d/60-business-6193.conf
ready=${FYONA_PROD_READY:-https://api.fyonacompany.com/api/v1/health/ready}
ssh_() { ssh -i "$key" -o BatchMode=yes "root@$host" "$@"; }
work=$(cd "$(dirname "$0")/../../.." && pwd)

src="$base/releases/$name"
test -d "$src/backend/app" || { echo "no such release on this server: $name"; exit 2; }
grep -q "$src/" "$drop" || { echo "refused: $name is not the release running on the test server"; exit 2; }
curl -q --noproxy '*' -fsS --max-time 8 https://qa.fyonacompany.com:18443/api/v1/health/ready | grep -q '"ready"' \
  || { echo "refused: the test server is not healthy on this release"; exit 2; }

# the tested files are the committed files, and that commit passed CI
if ! diff -rq -x __pycache__ "$work/backend/app" "$src/backend/app" >/dev/null; then
  echo "refused: the release differs from the working tree"; exit 2
fi
git -C "$work" diff --quiet HEAD -- backend/app tools/run_directory_pilot_lab.py \
  || { echo "refused: uncommitted backend changes"; exit 2; }
head=$(git -C "$work" rev-parse HEAD)
git -C "$work" fetch -q origin main
git -C "$work" merge-base --is-ancestor "$head" origin/main || { echo "refused: commit is not on GitHub main"; exit 2; }
if [ "${FYONA_SKIP_CI_CHECK:-0}" != 1 ]; then
  state=$(cd "$work" && gh run list --workflow ci.yml --commit "$head" --limit 1 --json conclusion -q '.[0].conclusion' 2>/dev/null || true)
  if [ "$state" != success ]; then
    # a commit that only touched files CI ignores has no run of its own: accept the latest backend commit's run
    last=$(git -C "$work" log -1 --format=%H -- backend tools/run_directory_pilot_lab.py)
    state=$(cd "$work" && gh run list --workflow ci.yml --commit "$last" --limit 1 --json conclusion -q '.[0].conclusion' 2>/dev/null || true)
  fi
  [ "$state" = success ] || { echo "refused: GitHub CI has not succeeded for this code (state: ${state:-none})"; exit 2; }
fi

previous=$(ssh_ "sed -n 's#.*\($base/releases/[^/]*\)/tools.*#\1#p' $drop | head -1")
test -n "$previous"
[ "$previous" != "$src" ] || { echo "production already runs $name"; exit 0; }
echo "production now: $previous"

echo "backup before deploy…"
ssh_ "systemctl start fyona-server-backup.service && systemctl show fyona-server-backup.service -p Result --value" | grep -qx success \
  || { echo "refused: production backup failed"; exit 3; }

echo "copy $name…"
ssh_ "install -d -m 0755 $src/tools $src/backend $src/rollback"
rsync -a --delete --exclude __pycache__ -e "ssh -i $key -o BatchMode=yes" "$src/backend/app/" "root@$host:$src/backend/app/"
rsync -a -e "ssh -i $key -o BatchMode=yes" "$src/tools/run_directory_pilot_lab.py" "root@$host:$src/tools/run_directory_pilot_lab.py"
sum_here=$(cd "$src" && find backend/app tools -type f ! -path '*/__pycache__/*' -print0 | sort -z | xargs -0 sha256sum | sha256sum)
sum_there=$(ssh_ "cd $src && find backend/app tools -type f ! -path '*/__pycache__/*' -print0 | sort -z | xargs -0 sha256sum | sha256sum")
[ "$sum_here" = "$sum_there" ] || { echo "copy mismatch"; exit 3; }

ssh_ "set -e
  chmod 0755 $src; find $src/backend -type d -exec chmod 0755 {} +; find $src/backend -type f -exec chmod 0644 {} +
  test -e $src/python || ln -s \"\$(readlink $previous/python)\" $src/python
  install -m 0600 $previous/rollback/ledger-continuity $src/rollback/ledger-continuity
  install -m 0600 $drop $src/rollback/60-business-6193.previous.conf
  sed 's#$previous#$src#g' $src/rollback/60-business-6193.previous.conf > $drop
  systemctl daemon-reload
  systemctl restart fyona-directory-qa-enroll"

for _ in $(seq 1 240); do
  if curl -q -fsS --max-time 5 "$ready" 2>/dev/null | grep -q '"ready"'; then
    ssh_ "sed -i 's#$previous#$src#g' /etc/fyona-backup/users-server.env 2>/dev/null || true"
    echo "production ready on $name (previous kept for rollback: $previous)"
    exit 0
  fi
  sleep 1
done
echo "NOT READY — restoring $previous"
ssh_ "install -m 0600 $src/rollback/60-business-6193.previous.conf $drop && systemctl daemon-reload && systemctl restart fyona-directory-qa-enroll"
exit 1
