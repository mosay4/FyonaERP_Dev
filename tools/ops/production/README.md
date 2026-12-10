# FYONA ERP — moving the users' server to production (KVM 4)

Prepared 10-12-2026. **Not executed**: the production server was not
available when this was written. Nothing here is proven on the real machine.

## What moves

The production server runs the same release and the same launcher as the
test server (`tools/run_directory_pilot_lab.py`, unit
`fyona-directory-qa-enroll`). It is brought up by the Recovery Center of
FYONA Control from the off-site backup (restic), which already restores the
runtime, the key files and the database, and was drilled offline on 08-12.
The write-freeze contract v2 (`docs/RECOVERY_SWITCH_CONTRACT.md`) keeps the
old and the new server from accepting writes at the same time.

## Order

1. New server: Ubuntu, PostgreSQL 18 binaries, restic, Caddy. No build tools,
   emulators or load generators on it.
2. Recovery Center → restore to the new server. It starts **on hold**
   (`reason: restored`): every write answers 503 and the apps keep their work.
3. Install `90-production.conf` (this folder) with the real
   `FYONA_PUBLIC_ORIGIN`; remove `70-memory.conf` and `80-scale.conf`.
   `systemctl daemon-reload`, restart the unit, check `/api/v1/health`.
4. TLS: a certificate for the production name next to the test name; the
   reverse proxy serves both names with the same rules as
   `/opt/fyona-directory-qa/tools/Caddyfile` (keep the 420 MB media relay
   block).
5. Owner approval → switch in the Recovery Center (hold OLD → final backup →
   restore → open NEW with `retired_instance`). DNS of the test name moves to
   the new server in the same step, so installed apps and the providers'
   webhooks (Stripe, Apple, SMS.to, Meta) keep their registered addresses.
6. After the switch: `APPLE_IAP_ENVIRONMENTS=Production,Sandbox` when the
   owner finishes the sandbox purchases; backups (`fyona-backup@users-server`)
   and the 5-minute monitor enabled on the new server.

## Still the owner's

- The production host name (a `*.fyonacompany.com` name on port 443 is
  recommended: some mobile networks filter unusual ports such as 18443).
- Access to the new server and the DNS change.
- Rotating any key is **not** part of this move; every key stays as it is.

## Capacity

See `../verification/load-20261210` and the report of 10-12. Measured on a
capped lab core, not on the production machine; repeat
`tools/loadtest/run_relay_load.sh` against a restored copy **before** the
switch, never while users are served.
