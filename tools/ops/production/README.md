# FYONA ERP — production server (Hostinger KVM 4)

Prepared and executed 10-12-2026 (see "What was done" at the end).

- Address: `https://api.fyonacompany.com` (HTTPS, port 443).
- Machine: 4 vCPU, 16 GB RAM, 200 GB NVMe, Ubuntu 26.04 LTS.
- First release on it: **Android only**. The iPhone build stays on the test
  server (`qa.fyonacompany.com:18443`), which keeps running unchanged.

## Files

| File | What it is | Checked how |
|---|---|---|
| `90-production.conf` | systemd drop-in: sizing, public address, environment label, no e-mail sign-in, memory protected from swap | values read by the launcher (unit tests of the launcher options); not started on a 16 GB machine |
| `Caddyfile.production` | reverse proxy for `api.fyonacompany.com:443`, same rules as the test proxy, automatic certificate | `caddy validate` passes |
| `purge_test_accounts.py` | removes the automated test accounts from the restored database; `--all-except-admin` removes every account except the internal platform identity | run on the production copy 10-12 with `--all-except-admin` (owner's decision): 35 users and organizations removed, 1 kept, guards on |
| `switch.sh`, `write_freeze.py` | moving the writer from the test server (hold, final copy, retire, open, forwards) | only `status` was run; the move of data was dropped when the owner declared all accounts trial |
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

## What was done (10-12-2026)

- KVM 4 (201.58.225.82): base packages, release `business-6193-relay.9330b596`,
  database restored from the off-site backup (starts on hold), drop-ins,
  Caddy with certificate for `api.fyonacompany.com`, firewall 22/80/443.
- Capacity (step 7): 1,002 / 2,001 / 4,002 connected devices passed with
  100,000 accounts; 6,000 failed on response time only. Proven: 4,002.
- Owner's decision: every account on the old server was a trial. On the
  production copy: `purge_test_accounts.py --all-except-admin --apply`, then
  the account-less leftovers were emptied (notifications, OTP rows, relay
  inboxes, chat, local-cash and merchant links, platform notices, admin
  operations). Kept: plans, app settings, banners, exchange rates, bank
  directory, platform bank accounts. Trial uploads moved to
  `/root/quarantine-trial-uploads-20261210` (banners stay).
- A separate admin-panel password for production (the test server keeps its
  own); the backup agent and FYONA Control use it.
- Monitor, daily encrypted backup, the FYONA Control probe and the hourly
  off-site backup agent run on KVM 4 (stopped on the test server); full
  restore drill passed there.
- The test server keeps running unchanged for the iPhone build. Because it is
  not retired, opening production for writes is NOT covered by the "old
  writer is retired" proof and waits for the owner's explicit decision.
