#!/usr/bin/env python3
"""Realistic relay stress (owner, 03-12). Runs INSIDE the isolated lab only,
against its own throw-away database: synthetic accounts, synthetic devices.

STRESS_CFG (JSON):
  registered   accounts that exist (org + owner + session + 3 device rows;
               10% of the idle ones also hold an undelivered backlog)
  active       accounts whose devices are connected during the test
  per_org      devices per active account
  steps        [[ops_per_second, seconds], ...]
  absent_pct   share of active accounts whose last device stays offline
               for the whole load, then comes back (catch-up)
  chaos        disconnect / lost response / lost ack probabilities
  kill_worker  SIGKILL one API worker in the middle of the first step

Every device keeps a small ledger (sales, returns, stock moves, price
changes with conflicts) built only from what it pushed and what it pulled,
applied once per operation id, in sequence order. At the end every device
of an account must hold exactly the operations the server sequenced, and
the same cash, stock and prices.

scenario.py BASE FIXTURE PGSOCK PGPORT OUT.json
"""
import asyncio
import base64
import json
import os
import random
import signal
import subprocess
import sys
import time
import uuid
from datetime import datetime, timedelta, timezone

import httpx
from jose import jwt

BASE, FIXTURE, PGSOCK, PGPORT, OUT = sys.argv[1:6]


async def _probe_ready(k):
    """Server readiness after a kill, on its own connection (not queued
    behind the devices' retries in the client pool)."""
    import httpx
    async with httpx.AsyncClient(base_url=BASE, timeout=5) as c:
        while time.monotonic() - k["at"] < 600:
            try:
                if (await c.get("/health")).status_code == 200:
                    k["health_ok_after_s"] = round(time.monotonic() - k["at"], 2)
                    return
            except Exception:
                pass
            await asyncio.sleep(0.25)
CFG = {"registered": 1000, "active": 100, "per_org": 3, "steps": [[10, 60]], "absent_pct": 10,
       "disconnect_per_s": 0.004, "lost_response": 0.03, "lost_ack": 0.03, "kill_worker": True,
       "skus": 20}
CFG.update(json.loads(os.environ.get("STRESS_CFG", "{}")))
PSQL = ["runuser", "-u", "postgres", "--", "/usr/lib/postgresql/18/bin/psql", "-h", PGSOCK, "-p", PGPORT,
        "-U", "postgres", "-At", "-v", "ON_ERROR_STOP=1"]
LAB_PID = int(os.environ["FYONA_LAB_PID"])
PAD = "x" * 420  # an encrypted app operation is roughly this size


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def sql(q, db="directory_pilot"):
    # The query goes in on stdin: a long IN (...) list overflows argv at 5,000+ devices.
    r = subprocess.run([*PSQL, "-d", db, "-q"], input=q, capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"psql: {r.stderr.strip()[:400]}")
    return r.stdout.strip()


def db_stats():
    x, read, write = sql("select sum(xact_commit+xact_rollback), sum(tup_returned+tup_fetched),"
                         " sum(tup_updated+tup_inserted+tup_deleted) from pg_stat_database", "postgres").split("|")
    return {"xact": int(x), "rows_read": int(read), "rows_written": int(write), "cpu": api_cpu(), "pg": pg_cpu(),
            **cg_stats(), "t": time.monotonic()}


CG = os.environ.get("LAB_CGROUP", "")


def cg_stats():
    """The lab's own cgroup (server + PostgreSQL + Redis, not the generator)."""
    try:
        st = dict(line.split() for line in open(f"{CG}/cpu.stat"))
        return {"cg_usage": int(st["usage_usec"]), "cg_thr": int(st.get("throttled_usec", 0)),
                "cg_mem": int(open(f"{CG}/memory.current").read()) // 2**20,
                "cg_peak": int(open(f"{CG}/memory.peak").read()) // 2**20 if os.path.exists(f"{CG}/memory.peak") else None}
    except (OSError, KeyError, ValueError):
        return {"cg_usage": 0, "cg_thr": 0, "cg_mem": None, "cg_peak": None}


def mem_available_mb():
    for line in open("/proc/meminfo"):
        if line.startswith("MemAvailable:"):
            return int(line.split()[1]) // 1024
    return 0


def _procs():
    parent, cmd = {}, {}
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                parent[pid] = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[1]
                cmd[pid] = open(f"/proc/{pid}/cmdline", "rb").read()
            except OSError:
                pass
    return parent, cmd


def _tree(roots, parent):
    mine, frontier = set(), set(roots)
    while frontier:
        mine |= frontier
        frontier = {p for p, pp in parent.items() if pp in frontier and p not in mine}
    return mine


def api_pids(workers_only=False):
    parent, cmd = _procs()
    out = []
    for pid in _tree({str(LAB_PID)}, parent):
        c = cmd.get(pid, b"")
        if workers_only:
            if b"multiprocessing" in c and b"spawn_main" in c:  # uvicorn workers, not the resource tracker
                out.append(pid)
        elif b"uvicorn" in c or b"main.app" in c or b"fyona_qa_server" in c or b"multiprocessing" in c:
            out.append(pid)
    return out


def pg_pids():
    """This lab's PostgreSQL only (its postmaster runs from the lab socket dir)."""
    parent, cmd = _procs()
    roots = {p for p, c in cmd.items() if PGSOCK.encode() in c and b"postgres" in c and b"psql" not in c}
    return list(_tree(roots, parent))


def _cpu(pids):
    total, tick = 0.0, os.sysconf("SC_CLK_TCK")
    for pid in pids:
        try:
            f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
            total += (int(f[11]) + int(f[12])) / tick
        except OSError:
            pass
    return total


def api_cpu():
    return _cpu(api_pids())


def pg_cpu():
    return _cpu(pg_pids())


def rss_mb(pids):
    total = 0
    for pid in pids:
        try:
            for line in open(f"/proc/{pid}/status"):
                if line.startswith("VmRSS:"):
                    total += int(line.split()[1])
        except OSError:
            pass
    return round(total / 1024)


def self_cpu():
    t = os.times()
    return t.user + t.system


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


def make_accounts(owner_email, n):
    t = time.monotonic()
    sql(f"""
    WITH src AS (SELECT u.*, o.id AS oid FROM users u JOIN organizations o ON o.id = u.organization_id
                 WHERE u.email = '{owner_email}'),
    ids AS (SELECT n, gen_random_uuid() AS uid, gen_random_uuid() AS org FROM generate_series(1, {n}) n),
    o AS (INSERT INTO organizations SELECT (jsonb_populate_record(NULL::organizations,
            to_jsonb(org0) || jsonb_build_object('id', ids.org, 'slug', 'load-' || ids.org))).*
          FROM ids, (SELECT * FROM organizations WHERE id = (SELECT oid FROM src)) org0 RETURNING id)
    INSERT INTO users SELECT (jsonb_populate_record(NULL::users, (to_jsonb(s) - 'oid') || jsonb_build_object(
            'id', ids.uid, 'organization_id', ids.org, 'email', 'load-' || ids.n || '@example.test',
            'phone_e164', NULL, 'phone', NULL, 'firebase_uid', NULL, 'public_code', NULL))).*
    FROM ids, src s;""")
    sql("""INSERT INTO user_sessions (id, user_id, refresh_token, is_active, is_primary, expires_at, created_at,
                                      last_activity, device_name)
           SELECT gen_random_uuid(), id, 'load-' || id, true, true, now() + interval '1 day', now(), now(), 'load'
           FROM users WHERE email LIKE 'load-%@example.test'""")
    rows = sql(f"SELECT u.id, u.organization_id, s.id FROM users u JOIN user_sessions s ON s.user_id = u.id"
               f" WHERE u.email LIKE 'load-%@example.test' ORDER BY u.email LIMIT {CFG['active']}")
    log(f"{n} registered accounts in {time.monotonic() - t:.0f}s")
    return [tuple(r.split("|")) for r in rows.splitlines()]


def idle_devices(active_orgs):
    """The registered accounts that are not connected still have their
    devices on file; 10% of them hold undelivered operations (an absent
    device), so the tables are the size they would be."""
    t = time.monotonic()
    keep = ",".join(f"'{o}'" for o in active_orgs)
    us = int(time.time() * 1e6)
    sql(f"""
    CREATE TEMP TABLE idle AS SELECT u.organization_id org, u.id uid,
           row_number() OVER () n FROM users u
    WHERE u.email LIKE 'load-%@example.test' AND u.organization_id NOT IN ({keep});
    INSERT INTO business_relay_replicas (id, organization_id, user_id, session_id, created_us, last_seen_us,
                                         resync_required, retired)
    SELECT gen_random_uuid(), org, uid, NULL, {us}, {us} - (random()*30*86400e6)::bigint, false, false
    FROM idle, generate_series(1, 3);
    INSERT INTO business_relay_heads SELECT org, 40 FROM idle;
    CREATE TEMP TABLE backlog AS SELECT gen_random_uuid() id, i.org, i.uid, g seq,
           (SELECT r.id FROM business_relay_replicas r WHERE r.organization_id = i.org LIMIT 1) src,
           (SELECT r.id FROM business_relay_replicas r WHERE r.organization_id = i.org OFFSET 1 LIMIT 1) dst
    FROM idle i, generate_series(38, 40) g WHERE i.n % 10 = 0;
    INSERT INTO business_relay_ops (id, organization_id, branch_id, seq, kind, replica_id, actor_user_id,
                                    payload, created_us)
    SELECT id, org, NULL, seq, 'ops', src, uid, convert_to(repeat('x', 420), 'UTF8'), {us} FROM backlog;
    INSERT INTO business_relay_inbox (op_id, replica_id) SELECT id, dst FROM backlog;
    ANALYZE;""")
    sizes = sql("SELECT pg_size_pretty(pg_database_size('directory_pilot')),"
                " (SELECT count(*) FROM business_relay_replicas), (SELECT count(*) FROM business_relay_inbox)")
    log(f"idle devices + backlog in {time.monotonic() - t:.0f}s: db/replicas/inbox {sizes}")
    return sizes


def pct(xs, p):
    xs = sorted(xs)
    return round(xs[min(len(xs) - 1, int(p * len(xs)))], 3) if xs else None


class Device:
    def __init__(self, org, h, rid, absent):
        self.org, self.h, self.rid = org, h, rid
        self.absent = absent           # offline for the whole load
        self.online = not absent
        self.online_since = 0.0
        self.queue = []                # made offline, not pushed yet
        self.known = {}                # op id -> (seq, payload): own + pulled
        self.max_seq = 0
        self.req = None
        self.came_back = asyncio.Event()
        if not absent:
            self.came_back.set()


class Org:
    def __init__(self, h):
        self.h = h
        self.devices = []
        self.expected = {}             # op id -> (seq, payload) as sequenced by the server


async def main():
    fx = json.load(open(FIXTURE))
    accounts = make_accounts(fx["owner"]["email"], CFG["registered"])
    secret = jwt_secret()
    now = datetime.now(timezone.utc)

    def token(uid, org, sid):
        return jwt.encode({"sub": uid, "org": org, "sid": sid, "role": "owner", "type": "access", "iat": now,
                           "exp": now + timedelta(hours=3), "jti": str(uuid.uuid4())}, secret, algorithm="HS256")

    per = CFG["per_org"]
    ndev = len(accounts) * per
    limits = httpx.Limits(max_connections=ndev + 200, max_keepalive_connections=ndev + 200)
    st = {"requests": 0, "errors": {}, "live": [], "catchup": [], "push_ms": [], "resend_same_seq": 0,
          "resend_new_seq": 0, "redelivered": 0, "out_of_order": 0, "disconnects": 0, "ops": 0,
          "conflict_pairs": 0, "queued_offline": 0, "resend_unanswered": 0, "sequenced": [], "push_ok": []}
    sent_at = {}
    step_idx = [0]
    step_of = {}
    by_step = {}

    def err(k):
        st["errors"][str(k)] = st["errors"].get(str(k), 0) + 1

    Client = httpx.AsyncClient
    if os.environ.get("FAST_CLIENT"):
        import fastclient
        Client = fastclient.AsyncClient
    async with Client(base_url=BASE, timeout=60, limits=limits) as c:
        orgs = []
        sem = asyncio.Semaphore(20)

        async def setup(i, uid, org, sid):
            o = Org({"Authorization": f"Bearer {token(uid, org, sid)}"})
            absent_org = random.random() * 100 < CFG["absent_pct"]
            for k in range(per):
                d = Device(o, o.h, uuid.uuid4(), absent_org and k == per - 1)
                async with sem:
                    for path in ("/business-relay/register", "/business-relay/snapshot/applied"):
                        for _ in range(5):
                            rr = await c.post(path, json={"replica_id": str(d.rid)}, headers=o.h)
                            if rr.status_code == 200:
                                break
                            await asyncio.sleep(1)
                        else:
                            raise RuntimeError(f"{path} {rr.status_code} {rr.text[:200]}")
                o.devices.append(d)
            orgs.append(o)
        t = time.monotonic()
        await asyncio.gather(*(setup(i, u, o, s) for i, (u, o, s) in enumerate(accounts)))
        log(f"{ndev} devices registered in {time.monotonic() - t:.0f}s")
        sizes = idle_devices([a[1] for a in accounts])
        stop = [False]

        def apply(d, items):
            fresh = []
            for it in items:
                if it["id"] in d.known:
                    st["redelivered"] += 1      # applied once only (same id)
                    continue
                if it["seq"] < d.max_seq:
                    st["out_of_order"] += 1
                d.max_seq = max(d.max_seq, it["seq"])
                d.known[it["id"]] = (it["seq"], json.loads(base64.b64decode(it["payload"])))
                fresh.append(it["id"])
            t = time.monotonic()
            for oid in fresh:
                if oid in sent_at:
                    if d.online_since <= sent_at[oid]:
                        st["live"].append(t - sent_at[oid])
                        by_step.setdefault(step_of.get(oid, -1), []).append(t - sent_at[oid])
                    else:
                        st["catchup"].append(t - sent_at[oid])

        async def device_loop(d):
            await asyncio.sleep(random.random() * 5)
            while not stop[0]:
                await d.came_back.wait()
                if stop[0]:
                    break
                d.req = asyncio.create_task(c.post("/business-relay/pull", headers=d.h,
                                                   json={"replica_id": str(d.rid), "wait": 25}))
                try:
                    rr = await d.req
                except asyncio.CancelledError:
                    if stop[0]:
                        break
                    continue                    # network dropped: offline now
                except httpx.HTTPError as e:
                    err(type(e).__name__)
                    await asyncio.sleep(2)
                    continue
                st["requests"] += 1
                if rr.status_code != 200:
                    err(rr.status_code)
                    await asyncio.sleep(2)
                    continue
                items = (rr.json().get("data") or {}).get("items") or []
                if not items or not d.online:
                    continue
                apply(d, items)
                if random.random() < CFG["lost_ack"]:
                    continue                    # app closed before the ack: sent again
                try:
                    ra = await c.post("/business-relay/ack", headers=d.h,
                                      json={"replica_id": str(d.rid), "ids": [it["id"] for it in items]})
                    st["requests"] += 1
                    if ra.status_code != 200:
                        err(f"ack{ra.status_code}")
                except httpx.HTTPError as e:
                    err(f"ack{type(e).__name__}")

        async def push(d, items):
            t0 = time.monotonic()
            for it in items:
                sent_at.setdefault(it["id"], t0)
                step_of.setdefault(it["id"], step_idx[0])
            body = {"replica_id": str(d.rid), "items": items}
            # The app keeps its outbox until the server answers (here: up to 20 minutes).
            give_up = time.monotonic() + 1200
            attempt = -1
            while True:
                attempt += 1
                if time.monotonic() > give_up:
                    err("push_gave_up")
                    return
                try:
                    rr = await c.post("/business-relay/push", headers=d.h, json=body)
                    st["requests"] += 1
                    if rr.status_code == 200:
                        break
                    err(f"push{rr.status_code}")
                except httpx.HTTPError as e:
                    err(f"push{type(e).__name__}")
                await asyncio.sleep(min(1 + attempt, 8))  # the app retries the same operations
            st["push_ms"].append(1000 * (time.monotonic() - t0))
            st["push_ok"].append((t0, time.monotonic()))
            st["sequenced"].extend([time.monotonic()] * len(items))
            got = {x["id"]: x["seq"] for x in rr.json()["data"]["items"]}
            if random.random() < CFG["lost_response"]:
                await asyncio.sleep(1)              # answer lost on the way: sent again
                try:
                    rr2 = await c.post("/business-relay/push", headers=d.h, json=body)
                    st["requests"] += 1
                    again = {x["id"]: x["seq"] for x in rr2.json()["data"]["items"]} if rr2.status_code == 200 else None
                except httpx.HTTPError:
                    again = None
                for k, v in got.items():
                    if again is None:
                        st["resend_unanswered"] = st.get("resend_unanswered", 0) + 1
                    else:
                        st["resend_same_seq" if again.get(k) == v else "resend_new_seq"] += 1
            for it in items:
                d.known[it["id"]] = (got[it["id"]], it["payload"])
                d.org.expected[it["id"]] = (got[it["id"]], it["payload"])

        def op(kind, sku, n):
            q = random.randint(1, 5)
            p = {"t": kind, "sku": sku, "pad": PAD}
            if kind == "sale":
                p |= {"qty": q, "amt": q * 250}
            elif kind == "return":
                p |= {"qty": 1, "amt": 250}
            elif kind == "stock":
                p |= {"qty": random.randint(5, 40)}
            else:
                p |= {"price": random.randint(100, 999)}
            return {"id": str(uuid.uuid4()), "branch_id": None, "kind": "ops", "payload": p}

        def submit(d, items):
            st["ops"] += len(items)
            if d.online:
                bg.add(asyncio.create_task(push(d, items)))
            else:
                d.queue.extend(items)
                st["queued_offline"] += len(items)

        async def offline(d, secs):
            d.online = False
            st["disconnects"] += 1
            if d.req:
                d.req.cancel()
            d.came_back.clear()
            await asyncio.sleep(secs)
            d.online_since = time.monotonic()
            d.online = True
            while d.queue:
                items, d.queue = d.queue[:200], d.queue[200:]
                await push(d, items)
            d.came_back.set()

        bg = set()
        tasks = [asyncio.create_task(device_loop(d)) for o in orgs for d in o.devices]
        await asyncio.sleep(10)
        live_devs = [d for o in orgs for d in o.devices if not d.absent]
        a = db_stats()
        await asyncio.sleep(20)
        b = db_stats()
        idle = {"seconds": round(b["t"] - a["t"], 1),
                "api_cpu_pct": round(100 * (b["cpu"] - a["cpu"]) / (b["t"] - a["t"]), 1),
                "pg_cpu_pct": round(100 * (b["pg"] - a["pg"]) / (b["t"] - a["t"]), 1),
                "db_xact_per_s": round((b["xact"] - a["xact"]) / (b["t"] - a["t"]), 1)}
        log("idle", idle)
        steps = []
        killed = {}
        kills = []
        aborted = [None]

        async def watchdog():
            while not stop[0]:
                free = mem_available_mb()
                if free < CFG.get("min_free_mb", 700):
                    aborted[0] = f"machine memory low: {free} MB available"
                    log("ABORT", aborted[0])
                    return
                await asyncio.sleep(2)
        wd = asyncio.create_task(watchdog())
        for si, (rate, secs) in enumerate(CFG["steps"]):
            step_idx[0] = si
            a, g0, e0 = db_stats(), self_cpu(), dict(st["errors"])
            n0, pm0 = st["ops"], len(st["push_ms"])
            end = time.monotonic() + secs
            kill_at = time.monotonic() + secs / 2 if (si == 0 and CFG["kill_worker"]) or (
                si == 1 and CFG.get("restart_all")) else None
            s0 = len(st["sequenced"])
            nxt = time.monotonic()
            while time.monotonic() < end:
                if aborted[0]:
                    break
                if kill_at and time.monotonic() >= kill_at:
                    kill_at = None
                    ws = api_pids(workers_only=True)
                    if ws:
                        victims = ws if si == 1 else ws[:1]   # step 2: the whole server restarts
                        for w in victims:
                            os.kill(int(w), signal.SIGKILL)
                        kills.append({"what": "all workers (server restart)" if si == 1 else "one worker",
                                      "at": time.monotonic(), "errors_before": dict(st["errors"])})
                        killed = kills[-1]
                        log("killed", kills[-1]["what"], victims)
                        bg.add(asyncio.create_task(_probe_ready(kills[-1])))
                if random.random() < CFG["disconnect_per_s"] * len(live_devs) / rate:
                    d = random.choice(live_devs)
                    if d.online:
                        bg.add(asyncio.create_task(offline(d, random.uniform(5, 30))))
                o = random.choice(orgs)
                pool = [d for d in o.devices if not d.absent]
                r = random.random()
                if r < 0.10 and len(pool) >= 2:         # two cashiers change one price at once
                    st["conflict_pairs"] += 1
                    sku = f"p{random.randrange(CFG['skus'])}"
                    d1, d2 = random.sample(pool, 2)
                    submit(d1, [op("price", sku, 0)])
                    submit(d2, [op("price", sku, 0)])
                else:
                    kind = "sale" if r < 0.75 else "return" if r < 0.85 else "stock"
                    batch = [op(kind, f"p{random.randrange(CFG['skus'])}", 0)
                             for _ in range(1 if random.random() < 0.9 else random.randint(2, 5))]
                    submit(random.choice(pool), batch)
                nxt += 1 / rate
                await asyncio.sleep(max(0, nxt - time.monotonic()))
            b = db_stats()
            dt = b["t"] - a["t"]
            pm = st["push_ms"][pm0:]
            done = len(st["sequenced"]) - s0
            steps.append({
                "ops_per_s_target": rate, "seconds": secs, "ops": st["ops"] - n0,
                "ops_per_s_done": round((st["ops"] - n0) / dt, 1),
                "ops_per_s_sequenced_by_server": round(done / dt, 1),
                "ops_waiting_on_devices_at_end": st["ops"] - len(st["sequenced"]),
                "lab_cpu_pct": round((b["cg_usage"] - a["cg_usage"]) / 1e4 / dt, 1),
                "lab_throttled_pct": round((b["cg_thr"] - a["cg_thr"]) / 1e4 / dt, 1),
                "lab_mem_mb": b["cg_mem"], "lab_mem_peak_mb": b["cg_peak"],
                "machine_mem_available_mb": mem_available_mb(),
                "push_ms_p50": pct(pm, .5), "push_ms_p95": pct(pm, .95), "push_ms_p99": pct(pm, .99),
                "api_cpu_pct": round(100 * (b["cpu"] - a["cpu"]) / dt, 1),
                "pg_cpu_pct": round(100 * (b["pg"] - a["pg"]) / dt, 1),
                "generator_cpu_pct": round(100 * (self_cpu() - g0) / dt, 1),
                "db_xact_per_s": round((b["xact"] - a["xact"]) / dt, 1),
                "db_rows_written_per_s": round((b["rows_written"] - a["rows_written"]) / dt, 1),
                "api_rss_mb": rss_mb(api_pids()), "pg_rss_mb": rss_mb(pg_pids()),
                "inbox_rows_now": int(sql("SELECT count(*) FROM business_relay_inbox i JOIN business_relay_ops o"
                                          " ON o.id = i.op_id WHERE o.created_us > "
                                          f"{int((time.time() - 3600) * 1e6)}")),
                "errors": {k: v - e0.get(k, 0) for k, v in st["errors"].items() if v - e0.get(k, 0)},
            })
            log("step", steps[-1])
        # Recovery: no new sales; the absent devices come back.
        await asyncio.gather(*bg, return_exceptions=True)
        for k in kills:
            after = [done for start, done in st["push_ok"] if start >= k["at"]]
            k["first_success_after_s"] = round(min(after) - k["at"], 2) if after else None
            anyok = [done for start, done in st["push_ok"] if done > k["at"]]
            k["first_any_push_ok_after_s"] = round(min(anyok) - k["at"], 2) if anyok else None
            k["errors_caused"] = {e: v - k["errors_before"].get(e, 0) for e, v in st["errors"].items()
                                  if v - k["errors_before"].get(e, 0)}
        if killed:
            killed["workers_after"] = len(api_pids(workers_only=True))
        t_back = time.monotonic()
        for o in orgs:
            for d in o.devices:
                if d.absent:
                    d.absent = False
                    d.online, d.online_since = True, t_back
                    d.came_back.set()
        drained_at = None
        while time.monotonic() - t_back < 240:
            await asyncio.sleep(2)
            if all(set(d.known) >= set(o.expected) for o in orgs for d in o.devices if d.online):
                drained_at = time.monotonic()
                break
        # Back to normal after the pressure: single sales at a calm rate.
        step_idx[0] = len(steps)
        calm0 = len(st["live"])
        for _ in range(20):
            o = random.choice(orgs)
            d = random.choice([x for x in o.devices if x.online])
            await push(d, [op("sale", "p0", 0)])
            await asyncio.sleep(1)
        await asyncio.sleep(5)
        calm = st["live"][calm0:]
        stop[0] = True
        for o in orgs:
            for d in o.devices:
                d.came_back.set()
                if d.req:
                    d.req.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)

    # Integrity: what each device holds against what the server sequenced.
    def ledger(known):
        cash, stock, price = 0, {}, {}
        for seq, p in sorted(known.values(), key=lambda x: x[0]):
            if p["t"] == "sale":
                cash += p["amt"]; stock[p["sku"]] = stock.get(p["sku"], 0) - p["qty"]
            elif p["t"] == "return":
                cash -= p["amt"]; stock[p["sku"]] = stock.get(p["sku"], 0) + p["qty"]
            elif p["t"] == "stock":
                stock[p["sku"]] = stock.get(p["sku"], 0) + p["qty"]
            else:
                price[p["sku"]] = p["price"]
        return cash, stock, price

    integ = {"accounts": len(orgs), "devices": ndev, "missing_ops": 0, "extra_ops": 0, "seq_mismatch": 0,
             "seq_gaps_or_dupes": 0, "ledger_mismatch_devices": 0, "price_conflicts_disagree": 0}
    for o in orgs:
        seqs = sorted(s for s, _ in o.expected.values())
        if seqs != list(range(1, len(seqs) + 1)):
            integ["seq_gaps_or_dupes"] += 1
        want = ledger(o.expected)
        for d in o.devices:
            integ["missing_ops"] += len(set(o.expected) - set(d.known))
            integ["extra_ops"] += len(set(d.known) - set(o.expected))
            integ["seq_mismatch"] += sum(1 for k, v in d.known.items() if k in o.expected and o.expected[k][0] != v[0])
            got = ledger(d.known)
            if got[:2] != want[:2]:
                integ["ledger_mismatch_devices"] += 1
            if got[2] != want[2]:
                integ["price_conflicts_disagree"] += 1
    keep = ",".join(f"'{a[1]}'" for a in accounts)
    left = dict(zip(("inbox_rows", "ops_rows", "ops_without_inbox"), map(int, sql(
        f"SELECT (SELECT count(*) FROM business_relay_inbox i JOIN business_relay_ops o ON o.id = i.op_id"
        f" WHERE o.organization_id IN ({keep})), (SELECT count(*) FROM business_relay_ops WHERE organization_id"
        f" IN ({keep})), (SELECT count(*) FROM business_relay_ops o WHERE organization_id IN ({keep}) AND NOT EXISTS"
        f" (SELECT 1 FROM business_relay_inbox i WHERE i.op_id = o.id))").split("|"))))
    db_size_end = sql("SELECT pg_size_pretty(pg_database_size('directory_pilot'))")
    res = {
        "config": CFG, "registered": CFG["registered"], "connected_devices": ndev,
        "db_after_setup": sizes, "idle": idle, "steps": steps,
        "live_delivery": {"count": len(st["live"]), "p50": pct(st["live"], .5), "p95": pct(st["live"], .95),
                          "p99": pct(st["live"], .99), "max": pct(st["live"], 1)},
        "per_step_delivery": {str(k): {"count": len(v), "p50": pct(v, .5), "p95": pct(v, .95), "p99": pct(v, .99),
                                       "max": pct(v, 1)} for k, v in sorted(by_step.items())},
        "catchup_delivery": {"count": len(st["catchup"]), "p95": pct(st["catchup"], .95),
                             "max": pct(st["catchup"], 1)},
        "after_pressure_calm": {"count": len(calm), "p50": pct(calm, .5), "p95": pct(calm, .95),
                                "p99": pct(calm, .99)},
        "absent_back_drained_s": round(drained_at - t_back, 1) if drained_at else None,
        "worker_kill": {k: v for k, v in killed.items() if k != "at"},
        "kills": [{k: v for k, v in x.items() if k not in ("at", "errors_before")} for x in kills],
        "aborted": aborted[0],
        "db_size_end": db_size_end,
        "lab_mem_peak_mb": cg_stats()["cg_peak"],
        "chaos": {k: st[k] for k in ("disconnects", "queued_offline", "conflict_pairs", "resend_same_seq",
                                     "resend_new_seq", "resend_unanswered", "redelivered", "out_of_order")},
        "ops_total": st["ops"], "requests": st["requests"], "errors": st["errors"],
        "server_left_for_test_ops": left, "integrity": integ,
    }
    json.dump(res, open(OUT, "w"), indent=1)
    log(json.dumps({k: res[k] for k in ("live_delivery", "catchup_delivery", "errors", "integrity", "chaos")}))


if __name__ == "__main__":
    if os.environ.get("FAST_CLIENT"):
        import uvloop
        uvloop.install()
    asyncio.run(main())
