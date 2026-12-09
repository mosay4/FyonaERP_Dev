# Recovery switch — write-freeze contract v2 (08-12g)

For the Recovery Center of FYONA Control. Endpoint (admin, `maintenance` permission):
`GET|POST /api/v1/admin/maintenance/write-freeze` (through the bridge: `admin/maintenance/write-freeze`).

Refused writes answer `503`, plain text, `Retry-After: 60`. The apps treat that as «server unreachable»: work stays queued and is resent silently. Nothing is shown to users.

| Step | Server | Body | Effect |
|---|---|---|---|
| Maintenance pause | any | `{"frozen":true,"max_minutes":15}` | ends by itself (max 60 min) |
| Switch: before the final backup | OLD | `{"frozen":true,"hold":true}` | never ends by itself (no timer, survives restarts); a plain `{"frozen":false}` does not lift it |
| Switch cancelled | OLD | `{"frozen":false,"hold":false}` | open again |
| Switch done | OLD | `{"frozen":true,"retired":true}` | closed for good; also recorded in its database (a wiped state file + restart stays closed) |
| Rollback of a retirement | OLD | `{"frozen":false,"retired":false}` | open again |
| Proof | OLD | `GET` → `retired: true`, `instance: <id>` | |
| Open the restored server | NEW | `{"frozen":false,"hold":false,"retired_instance":"<OLD instance>"}` | opens only if the id equals the owner recorded in the restored database; then the NEW server owns it (restarts keep it open) |
| Old server gone for good (owner confirmation only) | NEW | `{"frozen":false,"hold":false,"old_server_gone":true}` | opens without proof |

A wrong or missing proof gets `409 {"code":"old_server_not_isolated"}`, and the server stays closed.

How a restored server knows it is restored:

- The database records its owner: the `app_config` key `write_freeze.owner`, encrypted.
- The server's own identity is `<state dir>/instance-id` plus `/etc/machine-id`. Neither is in the backup paths.
- A database restored onto another machine therefore starts on hold (`reason: "restored"`).
- Until this check has run once after start-up, every write answers the same 503. The check is retried while the database is unreachable.
- An unreadable state file counts as a hold.

`GET` returns `frozen, hold, retired, since, until, reason, instance, owner, retired_instances, verified`.

Drill: `tools/claude/fyona-switchover-drill.sh`. It runs two servers, each with its own PostgreSQL cluster, state folder and machine identity. Devices go through a gateway that cuts connections and loses replies. The drill covers a failed switch, crash restarts, a wiped state file and a stale device address, and then checks that nothing was lost or counted twice.
