#!/usr/bin/env python3
"""Synthetic relay load (owner, 03-12). Runs INSIDE the isolated lab only.

ORGS synthetic accounts (cloned from the lab's test owner, in the lab's own
throw-away database) with PER_ORG devices each long-poll like the app
(wait=25). First half idle, second half pushes at PUSH_RATE/s from random
accounts; each delivery to the account's other devices is timed. Measured
outside the API: HTTP results, DB transactions/rows (pg_stat_database) and
API CPU (/proc).

relay_load.py BASE FIXTURE PGSOCK PGPORT ORGS PER_ORG SECONDS PUSH_RATE OUT.json
"""
import asyncio
import json
import os
import random
import subprocess
import sys
import time
import uuid
from datetime import datetime, timedelta, timezone

import httpx
import jwt  # PyJWT

BASE, FIXTURE, PGSOCK, PGPORT = sys.argv[1:5]
ORGS, PER_ORG, SECONDS, RATE = int(sys.argv[5]), int(sys.argv[6]), float(sys.argv[7]), float(sys.argv[8])
OUT = sys.argv[9]
PSQL = ["runuser", "-u", "postgres", "--", "/usr/lib/postgresql/18/bin/psql", "-h", PGSOCK, "-p", PGPORT,
        "-U", "postgres", "-At", "-v", "ON_ERROR_STOP=1"]


def sql(q, db="directory_pilot"):
    r = subprocess.run([*PSQL, "-d", db, "-c", q], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"psql: {r.stderr.strip()[:400]}")
    return r.stdout.strip()


def db_stats():
    x, read, write = sql("select sum(xact_commit+xact_rollback), sum(tup_returned+tup_fetched),"
                         " sum(tup_updated+tup_inserted+tup_deleted) from pg_stat_database", "postgres").split("|")
    return {"xact": int(x), "rows_read": int(read), "rows_written": int(write)}


LAB_PID = int(os.environ["FYONA_LAB_PID"])


def api_pids():
    """Server processes of THIS lab only (its descendants): never another
    service on the machine."""
    parent = {}
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                parent[pid] = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[1]
            except OSError:
                pass
    mine, frontier = set(), {str(LAB_PID)}
    while frontier:
        mine |= frontier
        frontier = {p for p, pp in parent.items() if pp in frontier and p not in mine}
    out = []
    for pid in mine:
        try:
            cmd = open(f"/proc/{pid}/cmdline", "rb").read()
        except OSError:
            continue
        if (b"uvicorn" in cmd or b"main.app" in cmd or b"fyona_qa_server" in cmd
                or b"multiprocessing" in cmd):  # uvicorn worker processes
            out.append(pid)
    return out


def api_cpu():
    total, tick = 0.0, os.sysconf("SC_CLK_TCK")
    for pid in api_pids():
        try:
            f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
            total += (int(f[11]) + int(f[12])) / tick
        except OSError:
            pass
    return total


def api_rss_mb():
    total = 0
    for pid in api_pids():
        try:
            for line in open(f"/proc/{pid}/status"):
                if line.startswith("VmRSS:"):
                    total += int(line.split()[1])
        except OSError:
            pass
    return round(total / 1024)


def jwt_secret():
    for pid in api_pids():
        try:
            env = open(f"/proc/{pid}/environ", "rb").read().split(b"\0")
        except OSError:
            continue
        for kv in env:
            if kv.startswith(b"JWT_SECRET_KEY="):
                return kv.split(b"=", 1)[1].decode()
    raise RuntimeError("lab JWT secret not found")


def make_accounts(owner_email):
    """ORGS organizations + owners, cloned from the lab owner (synthetic)."""
    sql(f"""
    CREATE TEMP TABLE IF NOT EXISTS _x(n int);
    WITH src AS (SELECT u.*, o.id AS oid FROM users u JOIN organizations o ON o.id = u.organization_id
                 WHERE u.email = '{owner_email}'),
    ids AS (SELECT n, gen_random_uuid() AS uid, gen_random_uuid() AS org FROM generate_series(1, {ORGS}) n),
    o AS (INSERT INTO organizations SELECT (jsonb_populate_record(NULL::organizations,
            to_jsonb(org0) || jsonb_build_object('id', ids.org, 'slug', 'load-' || ids.org))).*
          FROM ids, (SELECT * FROM organizations WHERE id = (SELECT oid FROM src)) org0 RETURNING id)
    INSERT INTO users SELECT (jsonb_populate_record(NULL::users, (to_jsonb(s) - 'oid') || jsonb_build_object(
            'id', ids.uid, 'organization_id', ids.org, 'email', 'load-' || ids.n || '@example.test',
            'phone_e164', NULL, 'phone', NULL, 'firebase_uid', NULL, 'public_code', NULL))).*
    FROM ids, src s;""")
    # One live session each: the server checks it on every request (real cost).
    sql("""INSERT INTO user_sessions (id, user_id, refresh_token, is_active, is_primary, expires_at, created_at,
                                      last_activity, device_name)
           SELECT gen_random_uuid(), id, 'load-' || id, true, true, now() + interval '1 day', now(), now(), 'load'
           FROM users WHERE email LIKE 'load-%@example.test'""")
    rows = sql("SELECT u.id, u.organization_id, s.id FROM users u JOIN user_sessions s ON s.user_id = u.id"
               " WHERE u.email LIKE 'load-%@example.test'")
    return [tuple(r.split("|")) for r in rows.splitlines()]


async def main():
    fx = json.load(open(FIXTURE))
    accounts = make_accounts(fx["owner"]["email"])
    secret = jwt_secret()
    now = datetime.now(timezone.utc)

    def token(uid, org, sid):
        return jwt.encode({"sub": uid, "org": org, "sid": sid, "role": "owner", "type": "access", "iat": now,
                           "exp": now + timedelta(hours=2), "jti": str(uuid.uuid4())}, secret, algorithm="HS256")

    devices = ORGS * PER_ORG
    limits = httpx.Limits(max_connections=devices + 100, max_keepalive_connections=devices + 100)
    stats = {"requests": 0, "errors": {}, "latency": []}

    def err(k):
        stats["errors"][str(k)] = stats["errors"].get(str(k), 0) + 1

    async with httpx.AsyncClient(base_url=BASE, timeout=90, limits=limits) as c:
        orgs = []
        sem = asyncio.Semaphore(20)

        async def setup(uid, org, sid):
            h = {"Authorization": f"Bearer {token(uid, org, sid)}"}
            reps = [uuid.uuid4() for _ in range(PER_ORG)]
            async with sem:
                for rid in reps:
                    for path in ("/business-relay/register", "/business-relay/snapshot/applied"):
                        for _ in range(5):
                            rr = await c.post(path, json={"replica_id": str(rid)}, headers=h)
                            if rr.status_code == 200:
                                break
                            await asyncio.sleep(1)
                        else:
                            raise RuntimeError(f"{path} {rr.status_code} {rr.text[:200]}")
            orgs.append((h, reps))
        await asyncio.gather(*(setup(u, o, sid) for u, o, sid in accounts))
        expect: dict = {}
        stop = time.monotonic() + SECONDS

        async def device(h, rid):
            await asyncio.sleep(random.random() * 5)  # devices don't start in the same millisecond
            while time.monotonic() < stop:
                try:
                    rr = await c.post("/business-relay/pull", json={"replica_id": str(rid), "wait": 25}, headers=h)
                    stats["requests"] += 1
                    if rr.status_code != 200:
                        err(rr.status_code)
                        await asyncio.sleep(2)
                        continue
                    items = (rr.json().get("data") or {}).get("items") or []
                    if items:
                        t = time.monotonic()
                        for it in items:
                            if it["id"] in expect:
                                stats["latency"].append(t - expect[it["id"]])
                        ra = await c.post("/business-relay/ack", headers=h,
                                          json={"replica_id": str(rid), "ids": [it["id"] for it in items]})
                        stats["requests"] += 1
                        if ra.status_code != 200:
                            err(f"ack{ra.status_code}")
                except httpx.HTTPError as e:
                    err(type(e).__name__)
                    await asyncio.sleep(2)

        tasks = [asyncio.create_task(device(h, r)) for h, reps in orgs for r in reps]
        await asyncio.sleep(8)  # every device is waiting
        d0, cpu0, t0 = db_stats(), api_cpu(), time.monotonic()
        await asyncio.sleep(max(5.0, (stop - time.monotonic()) / 2))
        d1, cpu1, t1 = db_stats(), api_cpu(), time.monotonic()
        rss = api_rss_mb()
        pushes = 0
        push_times: list = []
        # The sender is another phone: its own connection, not one borrowed
        # from the thousand long polls.
        pc = httpx.AsyncClient(base_url=BASE, timeout=90)
        while time.monotonic() < stop - 30:
            h, reps = random.choice(orgs)
            oid = str(uuid.uuid4())
            expect[oid] = time.monotonic()
            try:
                rr = await pc.post("/business-relay/push", headers=h, json={"replica_id": str(reps[0]), "items": [
                    {"id": oid, "branch_id": None, "kind": "ops", "payload": {"synthetic": pushes}}]})
                if rr.status_code != 200:
                    err(f"push{rr.status_code}")
            except httpx.HTTPError as e:
                err(f"push{type(e).__name__}")
            # How long the sender waited for its own answer (07-12: the wake
            # figure below starts before the push, so a slow push hides in it).
            push_times.append(time.monotonic() - expect[oid])
            pushes += 1
            await asyncio.sleep(1 / RATE)
        await pc.aclose()
        d2, cpu2, t2 = db_stats(), api_cpu(), time.monotonic()
        await asyncio.gather(*tasks)
    lat = sorted(stats["latency"])
    pct = lambda p: round(lat[min(len(lat) - 1, int(p * len(lat)))], 3) if lat else None
    pt = sorted(push_times)
    ppct = lambda p: round(pt[min(len(pt) - 1, int(p * len(pt)))], 3) if pt else None
    per = lambda a, b, k, s: round((b[k] - a[k]) / s, 1)
    res = {
        "orgs": ORGS, "devices_per_org": PER_ORG, "devices": devices, "requests": stats["requests"],
        "errors": stats["errors"], "api_rss_mb": rss,
        "idle": {"seconds": round(t1 - t0, 1), "db_xact_per_s": per(d0, d1, "xact", t1 - t0),
                 "db_rows_read_per_s": per(d0, d1, "rows_read", t1 - t0),
                 "db_rows_written_per_s": per(d0, d1, "rows_written", t1 - t0),
                 "api_cpu_percent": round(100 * (cpu1 - cpu0) / (t1 - t0), 1)},
        "pushes": {"count": pushes, "rate_per_s": RATE, "deliveries": len(lat),
                   "expected": pushes * (PER_ORG - 1), "push_p50_s": ppct(.5), "push_p95_s": ppct(.95),
                   "push_max_s": ppct(1.0), "wake_p50_s": pct(.5), "wake_p95_s": pct(.95),
                   "wake_p99_s": pct(.99), "db_xact_per_s": per(d1, d2, "xact", t2 - t1),
                   "api_cpu_percent": round(100 * (cpu2 - cpu1) / (t2 - t1), 1)},
    }
    json.dump(res, open(OUT, "w"), indent=1)
    print(json.dumps(res))


asyncio.run(main())
