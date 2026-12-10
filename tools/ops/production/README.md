# FYONA ERP — production server (Hostinger KVM 4)

Prepared 10-12-2026. **Not executed**: the production server was not
available when this was written. Every file here was checked on the test
machine as far as that is possible (stated per file); nothing is proven on
the real machine yet.

- Address: `https://api.fyonacompany.com` (HTTPS, port 443).
- Machine: 4 vCPU, 16 GB RAM, 200 GB NVMe, Ubuntu 26.04 LTS.
- First release on it: **Android only**. The iPhone build stays on the test
  server (`qa.fyonacompany.com:18443`), which keeps running unchanged.

## Files

| File | What it is | Checked how |
|---|---|---|
| `90-production.conf` | systemd drop-in: sizing, public address, environment label, no e-mail sign-in, memory protected from swap | values read by the launcher (unit tests of the launcher options); not started on a 16 GB machine |
| `Caddyfile.production` | reverse proxy for `api.fyonacompany.com:443`, same rules as the test proxy, automatic certificate | `caddy validate` passes |
| `purge_test_accounts.py` | removes the automated test accounts from the restored database | run on a private copy of the test database: 27 test users and organizations removed, the 9 real ones byte-identical, guards back on |
| `capacity_test.sh` | load + integrity test of the new machine before it opens | harness is the one used on 03/04/10-12; the wrapper was run here at a small size |

## Order of work on the new server

1. **Base**: Ubuntu, PostgreSQL 18 binaries, restic, Caddy. No build tools,
   emulators or other projects on this machine.
2. **Restore** with the Recovery Center (FYONA Control) from the off-site
   backup. The restored server starts **on hold** (`reason: restored`): every
   write answers 503. It stays on hold through steps 3–7.
3. **Settings**: install `90-production.conf` as
   `/etc/systemd/system/fyona-directory-qa-enroll.service.d/90-production.conf`,
   remove the test machine's `70-memory.conf` and `80-scale.conf`,
   `systemctl daemon-reload`, restart the unit.
4. **Proxy**: `Caddyfile.production` with `FYONA_UPSTREAM` = the API port of
   the unit (18085 on the test machine) and `FYONA_ACME_EMAIL`. DNS
   `api.fyonacompany.com` → this server; ports 80 and 443 open.
5. **Test accounts** (server still on hold):
   `purge_test_accounts.py --database-url … --state-file …/write-freeze.json`
   prints the list and changes nothing; read it; then the same with
   `--apply`. The test server's own data is never touched: the tool refuses
   to run on a server that is open for writes.
   The test invitations and the pinned test branch are **settings of the
   test unit** (`FYONA_QA_DIRECTORY_INVITES` is built from files named
   `business-probe-email-*` in the state folder): remove those files and the
   `fixture.json` passwords on production after the purge.
6. **Checks**: `/api/v1/health` answers `environment: production`; `/docs`,
   `/metrics`, `/api/v1/admin/*` answer 404 from outside; e-mail sign-in
   answers 410; the full restore check of the Recovery Center is green.
7. **Capacity**: `capacity_test.sh` (isolated copy of the server on this
   machine; refuses to run once the real server is open). The last passing
   step is the proven capacity.
8. **Providers** (owner, in each provider's dashboard — keys are not
   changed, only the address they call):
   - Stripe: add the webhook endpoint for `https://api.fyonacompany.com/…`
     (a new endpoint has its own signing secret, which must be given to the
     server), or keep the current endpoint on the test server.
   - SMS.to and WhatsApp delivery receipts: callback address.
   - Apple server notifications: not needed yet (iPhone stays on the test
     server).
9. **Opening** needs the owner's approval: the Recovery Center opens the new
   server with the proof that the old writer is retired (contract v2). The
   Android production build is published only after that.

## What does not move

Keys, integrations and signing material stay exactly as restored. No key is
rotated by this move.

## Capacity

Measured on a capped core of the shared test machine (10-12): about 1,000
connected devices per core with 100,000 registered accounts and nothing
lost. The figure for this machine comes from step 7, not from arithmetic.
KVM 8 (8 vCPU, 32 GB): see the note inside `90-production.conf`.
