#!/usr/bin/env bash
# tools/sync_lab/run.sh — see README.md. Needs PostgreSQL's programs, the
# backend's Python packages (PYTHON) and flutter. Everything it makes is in
# one temporary folder.
set -euo pipefail
PHONE_REF=${PHONE_REF:-f40fd8284ead8521cb6ab451a8450617c8285249}
here=$(git rev-parse --show-toplevel)
cd "$here"
py=${PYTHON:-python3}
pg=$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)
work=$(mktemp -d "${TMPDIR:-/tmp}/fyona-sync-XXXXXXXX")
as=(); [ "$(id -u)" = 0 ] && as=(runuser -u postgres --)
server=
cleanup() {
  [ -n "$server" ] && kill "$server" 2>/dev/null || true
  "${as[@]}" "$pg/pg_ctl" -D "$work/pg/data" -m fast -w stop >/dev/null 2>&1 || true
  git worktree remove --force "$work/phone" 2>/dev/null || true
  case "$work" in */fyona-sync-*) rm -rf -- "$work" ;; esac
}
trap cleanup EXIT
chmod 711 "$work"; mkdir "$work/pg" "$work/mirror" "$work/relay"
[ "$(id -u)" = 0 ] && chown postgres "$work/pg"
"${as[@]}" "$pg/initdb" -D "$work/pg/data" -U root --auth-local=trust --auth-host=reject >/dev/null
"${as[@]}" "$pg/pg_ctl" -D "$work/pg/data" -l "$work/pg/log" -o "-c listen_addresses='' -k $work/pg" -w start >/dev/null
"$pg/createdb" -h "$work/pg" -U root lab
port=$((20000 + RANDOM % 9000))
env PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$here/backend" JWT_SECRET_KEY=lab-only-not-a-secret-key-32-chars \
  DATABASE_URL="postgresql+asyncpg://root@/lab?host=$work/pg" REDIS_URL="unix://$work/none.sock" \
  CELERY_BROKER_URL=memory:// CELERY_RESULT_BACKEND=cache+memory:// ALLOWED_HOSTS='["127.0.0.1"]' \
  "$py" tools/sync_lab/serve.py "$port" "$work/relay/who.json" > "$work/server.log" 2>&1 &
server=$!

# The phone: its released source, only the lab's own files beside it.
git worktree add -q --detach "$work/phone" "$PHONE_REF"
mkdir -p "$work/phone/test/sync_lab" "$here/build/sync_lab_test"
cp tools/sync_lab/device.dart "$work/phone/test/sync_lab/device_test.dart"
cp tools/sync_lab/extra_phone.dart "$work/phone/test/sync_lab/extra.dart"
mkdir -p test/sync_lab
trap 'rm -rf -- "$here/test/sync_lab"; cleanup' EXIT
cp tools/sync_lab/device.dart test/sync_lab/device_test.dart
cp tools/sync_lab/extra_computer.dart test/sync_lab/extra.dart
# PROPOSAL=<patch>: a change proposed for BOTH editions, tried on both (the
# computer's source gets it back out at the end).
if [ -n "${PROPOSAL:-}" ]; then
  proposal=$(realpath "$PROPOSAL")
  (cd "$work/phone" && patch -s -p1 < "$proposal")
  patch -s -p1 < "$proposal"
  trap 'patch -s -R -p1 < "$proposal"; rm -rf -- "$here/test/sync_lab"; cleanup' EXIT
fi
(cd "$work/phone" && flutter pub get ${PUB_FLAGS:-} >/dev/null)

defines=(--dart-define=FYONA_DIRECTORY_PILOT=true --dart-define=FYONA_DIRECTORY_PILOT_SIGNUP=true
  --dart-define=FYONA_BUSINESS_LEDGER_QA=true --dart-define=FYONA_BUSINESS_CASH_RELAY_QA=true)
go() { # mode role folder
  (cd "$3" && SYNC_MODE=$1 SYNC_ROLE=$2 SYNC_DIR="$work/$1" SYNC_PORT=$port \
    flutter test --no-pub "${defines[@]}" -r expanded test/sync_lab/device_test.dart 2>&1 | sed "s/^/[$2] /")
}
echo "phone = $PHONE_REF, computer = $(git rev-parse HEAD)"
if [ -z "${SKIP_MIRROR:-}" ]; then
go mirror phone "$work/phone"
go mirror computer "$here"
if ! diff "$work/mirror/mirror-phone.json" "$work/mirror/mirror-computer.json" > "$work/mirror.diff"; then
  echo "MIRROR DIFFERS"; "$py" tools/sync_lab/diff.py "$work"/mirror/mirror-{phone,computer}.json; exit 1
fi
echo "SAME  mirror: $(wc -l < "$work/mirror/mirror-phone.json") rows, the same rules on both"
fi
[ -z "${SKIP_RELAY:-}" ] || exit 0
for _ in $(seq 60); do [ -s "$work/relay/who.json" ] && curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 1; done
[ -s "$work/relay/who.json" ] || { cat "$work/server.log"; exit 1; }
go relay phone "$work/phone" & a=$!
go relay computer "$here" & b=$!
ok=0; wait $a || ok=1; wait $b || ok=1
[ $ok = 0 ] || tail -30 "$work/server.log"
exit $ok
