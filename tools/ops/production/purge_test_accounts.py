#!/usr/bin/env python3
"""Remove the automated TEST accounts from a database that is being prepared
for production. Never for the test server itself.

What counts as a test account (nothing else is touched):
  * a user whose e-mail ends with ``@example.test`` (a reserved name that can
    never receive mail), or whose phone starts with ``+1202555`` (numbers
    reserved for fiction);
  * an organization ALL of whose users are such accounts.

How it stays safe:
  * dry run unless ``--apply`` is given: it prints what would go and changes
    nothing;
  * it refuses to run unless the server is CLOSED for writes (the restored
    production server starts "on hold"; the live test server is open, so the
    tool cannot run against it by mistake) — ``--state-file`` points at the
    server's ``write-freeze.json``;
  * rows are found by following the database's own foreign keys from the test
    users/organizations, plus tables that carry ``user_id``/``organization_id``
    without a foreign key;
  * it stops if a row to delete belongs to a REAL organization, or if a test
    organization holds a paid subscription payment;
  * everything happens in ONE transaction; before committing it checks that
    every table lost exactly the rows listed and that every real user and
    organization is still there. Any difference: rollback.

Usage (on the new server, as the service's database user):
  purge_test_accounts.py --database-url postgresql://… --state-file …/write-freeze.json
  purge_test_accounts.py … --apply
"""
import argparse
import asyncio
import json
import sys
import time

TEST_USER = "(lower(coalesce(u.email, '')) LIKE '%@example.test' OR coalesce(u.phone_e164, u.phone, '') LIKE '+1202555%')"
# --all-except-admin (owner's decision 10-12-2026: every account on the old
# server was a trial): everyone goes except the internal platform identity.
ALL_BUT_ADMIN = "(u.is_platform_admin IS NOT TRUE)"
GUARDS = ("qa_ledger_guard", "fyona_qa_directory_guard")
LOOSE_COLUMNS = ("user_id", "organization_id")  # followed even without a foreign key


def closed_for_writes(path: str) -> bool:
    """Same reading as app.core.write_freeze.state(): hold, retired, an
    unexpired freeze, or an unreadable file all mean closed."""
    try:
        with open(path, encoding="utf-8") as f:
            raw = json.load(f)
    except FileNotFoundError:
        return False
    except (OSError, ValueError):
        return True
    if not isinstance(raw, dict):
        return True
    until = raw.get("until")
    return raw.get("retired") is True or raw.get("hold") is True or (
        raw.get("frozen") is True and isinstance(until, (int, float)) and until > time.time())


def q(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


async def run(conn, apply: bool, out=print, everyone: bool = False) -> int:
    who = ALL_BUT_ADMIN if everyone else TEST_USER
    tables = [r["t"] for r in await conn.fetch(
        "SELECT c.relname t FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
        "WHERE n.nspname = 'public' AND c.relkind = 'r' ORDER BY 1")]
    fks = await conn.fetch("""
        SELECT c.conname, cl.relname child, pl.relname parent, c.confdeltype::text rule,
               (SELECT array_agg(a.attname ORDER BY k.ord) FROM unnest(c.conkey) WITH ORDINALITY k(att, ord)
                  JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.att) child_cols,
               (SELECT array_agg(a.attname ORDER BY k.ord) FROM unnest(c.confkey) WITH ORDINALITY k(att, ord)
                  JOIN pg_attribute a ON a.attrelid = c.confrelid AND a.attnum = k.att) parent_cols
        FROM pg_constraint c
        JOIN pg_class cl ON cl.oid = c.conrelid JOIN pg_namespace cn ON cn.oid = cl.relnamespace
        JOIN pg_class pl ON pl.oid = c.confrelid JOIN pg_namespace pn ON pn.oid = pl.relnamespace
        WHERE c.contype = 'f' AND cn.nspname = 'public' AND pn.nspname = 'public'""")
    columns = {}
    for r in await conn.fetch("SELECT table_name t, column_name c, data_type d FROM information_schema.columns "
                              "WHERE table_schema = 'public'"):
        columns.setdefault(r["t"], {})[r["c"]] = r["d"]

    tx = conn.transaction()
    await tx.start()
    try:
        await conn.execute("LOCK TABLE users, organizations IN SHARE ROW EXCLUSIVE MODE")
        before = {t: await conn.fetchval(f"SELECT count(*) FROM {q(t)}") for t in tables}
        for t in tables:
            await conn.execute(f"CREATE TEMP TABLE {q('doomed_' + t)} (tid tid PRIMARY KEY) ON COMMIT DROP")
        await conn.execute(f"CREATE TEMP TABLE doomed_user_ids ON COMMIT DROP AS SELECT u.id FROM users u WHERE {who}")
        # In the "everyone" mode an organization with no users at all goes too.
        has_users = "TRUE" if everyone else "EXISTS (SELECT 1 FROM users u WHERE u.organization_id = o.id)"
        await conn.execute(f"""CREATE TEMP TABLE doomed_org_ids ON COMMIT DROP AS
            SELECT o.id FROM organizations o
            WHERE {has_users}
              AND NOT EXISTS (SELECT 1 FROM users u WHERE u.organization_id = o.id
                              AND u.id NOT IN (SELECT id FROM doomed_user_ids))""")
        users = await conn.fetchval("SELECT count(*) FROM doomed_user_ids")
        orgs = await conn.fetchval("SELECT count(*) FROM doomed_org_ids")
        real_users = before["users"] - users
        real_orgs = before["organizations"] - orgs
        out(f"test users: {users} of {before['users']}   test organizations: {orgs} of {before['organizations']}")
        if not users and not orgs:
            out("nothing to remove")
            await tx.rollback()
            return 0

        await conn.execute("INSERT INTO doomed_users SELECT ctid FROM users WHERE id IN (SELECT id FROM doomed_user_ids)")
        await conn.execute("INSERT INTO doomed_organizations SELECT ctid FROM organizations WHERE id IN (SELECT id FROM doomed_org_ids)")
        for t in tables:
            if t in ("users", "organizations"):
                continue
            for col, ids in (("user_id", "doomed_user_ids"), ("organization_id", "doomed_org_ids")):
                if columns[t].get(col) == "uuid" and col in LOOSE_COLUMNS:
                    await conn.execute(
                        f"INSERT INTO {q('doomed_' + t)} SELECT ctid FROM {q(t)} WHERE {q(col)} IN (SELECT id FROM {ids}) "
                        f"ON CONFLICT DO NOTHING")
        # Follow the foreign keys until nothing new is found. SET NULL/DEFAULT
        # rules are left to the database (the row stays, the pointer is cleared).
        follow = [f for f in fks if f["rule"] in ("a", "r", "c")]
        while True:
            added = 0
            for f in follow:
                join = " AND ".join(f"c.{q(cc)} = p.{q(pc)}" for cc, pc in zip(f["child_cols"], f["parent_cols"]))
                status = await conn.execute(
                    f"INSERT INTO {q('doomed_' + f['child'])} SELECT c.ctid FROM {q(f['child'])} c "
                    f"JOIN {q(f['parent'])} p ON {join} JOIN {q('doomed_' + f['parent'])} d ON d.tid = p.ctid "
                    f"ON CONFLICT DO NOTHING")
                added += int(status.split()[-1])
            if not added:
                break
        doomed = {t: await conn.fetchval(f"SELECT count(*) FROM {q('doomed_' + t)}") for t in tables}
        for t in sorted(t for t in tables if doomed[t]):
            out(f"  {t}: {doomed[t]} of {before[t]}")

        # A row of a REAL organization must never be on the list.
        stop = []
        for t in tables:
            if doomed[t] and t != "organizations" and columns[t].get("organization_id") == "uuid":
                n = await conn.fetchval(
                    f"SELECT count(*) FROM {q(t)} x JOIN {q('doomed_' + t)} d ON d.tid = x.ctid "
                    f"WHERE x.organization_id IS NOT NULL AND x.organization_id NOT IN (SELECT id FROM doomed_org_ids)")
                # A test user's own rows inside a real organization (a test
                # employee of a real shop) are that user's rows and may go only
                # when the table also names the user.
                if n and columns[t].get("user_id") == "uuid":
                    n = await conn.fetchval(
                        f"SELECT count(*) FROM {q(t)} x JOIN {q('doomed_' + t)} d ON d.tid = x.ctid "
                        f"WHERE x.organization_id IS NOT NULL AND x.organization_id NOT IN (SELECT id FROM doomed_org_ids) "
                        f"AND (x.user_id IS NULL OR x.user_id NOT IN (SELECT id FROM doomed_user_ids))")
                if n:
                    stop.append(f"{t}: {n} row(s) of a real organization")
        if not everyone and "stripe_payments" in columns and doomed.get("stripe_payments"):
            paid = await conn.fetchval(
                "SELECT count(*) FROM stripe_payments x JOIN doomed_stripe_payments d ON d.tid = x.ctid WHERE x.status = 'paid'")
            if paid:
                stop.append(f"stripe_payments: {paid} PAID payment(s) belong to a test organization")
        if stop:
            out("STOPPED — nothing was changed. Needs a person to look:")
            for s in stop:
                out("  " + s)
            await tx.rollback()
            return 2
        if not apply:
            out("dry run: nothing was changed (run again with --apply)")
            await tx.rollback()
            return 0

        left = {t for t in tables if doomed[t]}
        # The device-only guards refuse every server-side write on the ledger
        # tables (old seed rows of the test accounts live there). They are
        # switched off for the listed tables inside this transaction only and
        # are back on before it commits (checked below).
        guards = [(r["t"], r["g"]) for r in await conn.fetch(
            "SELECT c.relname t, g.tgname g FROM pg_trigger g JOIN pg_class c ON c.oid = g.tgrelid "
            "WHERE NOT g.tgisinternal AND g.tgname = ANY($1::text[]) AND g.tgenabled = 'O'", list(GUARDS))
            if r["t"] in left]
        for t, g in guards:
            await conn.execute(f"ALTER TABLE {q(t)} DISABLE TRIGGER {q(g)}")
        # A listed row is found again by its physical address. Deleting a
        # parent whose child uses ON DELETE SET NULL rewrites the child (new
        # address), so such a child is always deleted BEFORE its parent.
        cleared_by_parent = {(f["child"], f["parent"]) for f in fks
                             if f["rule"] in ("n", "d") and f["child"] != f["parent"]
                             and doomed[f["child"]] and doomed[f["parent"]]}
        for _ in range(len(tables) + 2):
            progressed = False
            for t in sorted(left):
                if any(parent == t and child in left for child, parent in cleared_by_parent):
                    continue  # its SET NULL children go first (see above)
                sp = conn.transaction()
                await sp.start()
                try:
                    await conn.execute(f"DELETE FROM {q(t)} WHERE ctid IN (SELECT tid FROM {q('doomed_' + t)})")
                    await sp.commit()
                    left.discard(t)
                    progressed = True
                except Exception as exc:  # a parent before its children: next pass
                    await sp.rollback()
                    if exc.__class__.__name__ not in ("ForeignKeyViolationError", "RestrictViolationError"):
                        raise
            if not left:
                break
            if not progressed:
                raise RuntimeError(f"could not delete from: {sorted(left)}")
        for t, g in guards:
            await conn.execute(f"ALTER TABLE {q(t)} ENABLE TRIGGER {q(g)}")
        wrong = []
        off = await conn.fetchval(
            "SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgname = ANY($1::text[]) AND tgenabled <> 'O'",
            list(GUARDS))
        if off:
            wrong.append(f"{off} device-only guard(s) not back on")
        for t in tables:
            after = await conn.fetchval(f"SELECT count(*) FROM {q(t)}")
            if after != before[t] - doomed[t]:
                wrong.append(f"{t}: expected {before[t] - doomed[t]}, found {after}")
        if await conn.fetchval("SELECT count(*) FROM users") != real_users:
            wrong.append("users: a real user is missing")
        if await conn.fetchval("SELECT count(*) FROM organizations") != real_orgs:
            wrong.append("organizations: a real organization is missing")
        if await conn.fetchval(f"SELECT count(*) FROM users u WHERE {who}"):
            wrong.append("users: a test user is still there")
        if wrong:
            out("ROLLED BACK — the result did not match the list:")
            for w in wrong:
                out("  " + w)
            await tx.rollback()
            return 3
        await tx.commit()
        out(f"removed. real users kept: {real_users}, real organizations kept: {real_orgs}")
        return 0
    except BaseException:
        try:
            await tx.rollback()
        except Exception:  # noqa: BLE001 - already closed
            pass
        raise


async def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--database-url", required=True)
    ap.add_argument("--state-file", required=True, help="the server's write-freeze.json")
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--all-except-admin", action="store_true",
                    help="remove EVERY account except the internal platform admin identity (needs the owner's decision)")
    args = ap.parse_args()
    if not closed_for_writes(args.state_file):
        print("refused: this server is OPEN for writes. The tool only runs on a server that is on hold "
              "(a restored production server before it is opened), never on the live test server.")
        return 4
    import asyncpg
    conn = await asyncpg.connect(args.database_url.replace("postgresql+asyncpg", "postgresql"))
    try:
        return await run(conn, args.apply, everyone=args.all_except_admin)
    finally:
        await conn.close()


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
