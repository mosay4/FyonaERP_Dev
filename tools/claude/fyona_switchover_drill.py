"""Switchover drill between two isolated FYONA servers (owner 08-12g).

Run through tools/claude/fyona-switchover-drill.sh (it creates the two
PostgreSQL clusters). Steps, each checked:

 1. Normal work on server A: three devices push, pull and acknowledge
    through a gateway that sometimes cuts connections and loses replies.
 2. A FAILED switch: hold on A (no expiry), A restarted (kill -9) during
    the hold, a hold that outlives its 1-minute timer, the restore to B
    fails → the Recovery Center cancels → A opens again.
 3. The real switch: hold on A, final backup of A restored into B's own
    cluster, B starts CLOSED (restored database), B restarted (kill -9)
    still closed, opening B without proof / with a wrong proof refused,
    A retired, A restarted and even its state file deleted: still closed,
    B opened with the instance id A reports, the gateway moves to B, one
    device keeps talking to A directly for a while (stale address).
 4. Everyone drains. Checks: every operation has ONE sequence number on
    every answer; sequence numbers on B are exactly 1..N (no gap = nothing
    lost, no extra = nothing counted twice); every device applied every
    other device's operation exactly once; A took no write after its hold.
"""
from __future__ import annotations

import asyncio
import json
import os
import random
import signal
import socket
import subprocess
import sys
import time
import uuid
from collections import Counter
from pathlib import Path

import httpx

DRILL = Path(os.environ["FYONA_DRILL_DIR"])
PY = os.environ["FYONA_DRILL_PY"]
PG = Path(os.environ["FYONA_DRILL_PG"])
API = "/api/v1"
MASTER = "drill-master-key-" + uuid.uuid4().hex
JWT = "drill-jwt-secret-" + uuid.uuid4().hex
RNG = random.Random(int(os.environ.get("DRILL_SEED", "6193")))
LOG: list[str] = []


def say(*a) -> None:
    line = " ".join(str(x) for x in a)
    LOG.append(line)
    print(line, flush=True)


def check(cond, what: str) -> None:
    if not cond:
        say("FAILED:", what)
        raise SystemExit(f"drill failed: {what}")
    say("  ok:", what)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def server_env(name: str) -> dict:
    sock = DRILL / name / "socket"
    return {
        "PATH": os.environ["PATH"], "HOME": os.environ.get("HOME", "/root"), "LANG": "C.UTF-8",
        "TMPDIR": "/tmp/opencode", "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONPATH": os.environ["PYTHONPATH"],
        "DATABASE_URL": f"postgresql+asyncpg://root@/fyona?host={sock}",
        "JWT_SECRET_KEY": JWT, "ADMIN_MASTER_KEY": MASTER,
        "ALLOWED_HOSTS": '["127.0.0.1","localhost"]',
        "REDIS_URL": f"unix://{sock}/no-redis.sock",
        "CELERY_BROKER_URL": "memory://", "CELERY_RESULT_BACKEND": "cache+memory://",
        # What systemd gives the real service: its own state folder.
        "STATE_DIRECTORY": str(DRILL / name / "state"),
        "FYONA_MACHINE_ID_FILE": str(DRILL / name / "machine-id"),
    }


# ── seeding (runs inside server A's environment) ─────────────────────────────
SEED = r'''
import asyncio, json, sys
from datetime import datetime, timedelta, timezone
from uuid import uuid4
async def main():
    from app.core.database import Base, async_session_factory, engine
    import app.main  # noqa: F401
    from app.core.security import create_access_token
    from app.domain.entities.auth_entities import Organization, User, UserSession
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    now = datetime.now(timezone.utc)
    async with async_session_factory() as db:
        org = Organization(name="Drill shop", slug="drill-" + uuid4().hex[:8], subscription_plan="business",
                           subscription_status="active", subscription_start_date=now - timedelta(days=5),
                           subscription_end_date=now + timedelta(days=60))
        ops = Organization(name="Drill ops", slug="ops-" + uuid4().hex[:8], subscription_plan="business",
                           subscription_status="active", subscription_start_date=now - timedelta(days=5),
                           subscription_end_date=now + timedelta(days=60))
        db.add_all([org, ops]); await db.flush()
        owner = User(organization_id=org.id, full_name="Owner", role="owner", email="o@drill.test",
                     status="active", phone="+967771110001", phone_country="YE", public_code="510001")
        admin = User(organization_id=ops.id, full_name="Recovery", role="owner", email="r@drill.test",
                     status="active", phone="+967771110002", phone_country="YE", public_code="510002",
                     is_platform_admin=True)
        db.add_all([owner, admin]); await db.flush()
        s1 = UserSession(user_id=owner.id, refresh_token=uuid4().hex, is_active=True, expires_at=now + timedelta(days=1))
        s2 = UserSession(user_id=admin.id, refresh_token=uuid4().hex, is_active=True, expires_at=now + timedelta(days=1))
        db.add_all([s1, s2]); await db.commit()
        out = {"owner": create_access_token(str(owner.id), str(org.id), "owner", str(s1.id)),
               "admin": create_access_token(str(admin.id), str(ops.id), "owner", str(s2.id))}
    await engine.dispose()
    print("SEED " + json.dumps(out))
asyncio.run(main())
'''


def seed() -> dict:
    r = subprocess.run([PY, "-c", SEED], env=server_env("a"), capture_output=True, text=True, timeout=300)
    line = [x for x in r.stdout.splitlines() if x.startswith("SEED ")]
    if r.returncode or not line:
        say(r.stderr[-3000:])
        raise SystemExit("seed failed")
    return json.loads(line[-1][5:])


# ── the two servers ─────────────────────────────────────────────────────────
class Server:
    def __init__(self, name: str):
        self.name, self.port, self.proc = name, free_port(), None

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    async def start(self) -> None:
        log = open(DRILL / self.name / "api.log", "ab")
        # argv[1] marks the process for the clean-up (dropped before uvicorn reads argv)
        boot = "import sys, uvicorn.main as m; sys.argv = sys.argv[:1] + sys.argv[2:]; m.main()"
        self.proc = subprocess.Popen(
            [PY, "-c", boot, f"fyona-switchover-drill-server {DRILL} {self.name}", "app.main:app",
             "--host", "127.0.0.1", "--port", str(self.port), "--log-level", "warning"],
            env=server_env(self.name), stdout=log, stderr=log, start_new_session=True)
        async with httpx.AsyncClient(timeout=2) as c:
            for _ in range(240):
                try:
                    if (await c.get(self.url + "/metrics")).status_code == 200:
                        return
                except httpx.HTTPError:
                    pass
                if self.proc.poll() is not None:
                    raise SystemExit(f"server {self.name} died: see {DRILL / self.name / 'api.log'}")
                await asyncio.sleep(0.25)
        raise SystemExit(f"server {self.name} did not start")

    def kill(self) -> None:
        """A crash, not a clean stop."""
        if self.proc and self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGKILL)
            self.proc.wait()

    async def restart(self) -> None:
        self.kill()
        await self.start()


# ── the gateway (domain / load balancer the devices use) ────────────────────
class Gateway:
    def __init__(self):
        self.port = free_port()
        self.target: Server | None = None
        self.mode = "normal"          # normal | cut | lose_reply | random
        self.server = None
        self.stats = Counter()

    async def start(self):
        self.server = await asyncio.start_server(self._client, "127.0.0.1", self.port)

    async def _client(self, reader, writer):
        mode = self.mode
        if mode == "random":
            mode = RNG.choice(["normal"] * 6 + ["cut", "lose_reply"])
        self.stats[mode] += 1
        if mode == "cut" or self.target is None:
            writer.close()
            return
        try:
            up_r, up_w = await asyncio.open_connection("127.0.0.1", self.target.port)
        except OSError:
            writer.close()
            return

        async def pipe(src, dst, deliver=True):
            try:
                while data := await src.read(65536):
                    if deliver:
                        dst.write(data)
                        await dst.drain()
            except (ConnectionError, OSError):
                pass
            finally:
                if deliver:
                    try:
                        dst.close()
                    except Exception:
                        pass

        # lose_reply: the request reaches the server, the answer never comes back.
        await asyncio.gather(pipe(reader, up_w), pipe(up_r, writer, deliver=(mode != "lose_reply")))
        writer.close()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"


# ── devices: a local queue, idempotent apply (like the app) ─────────────────
class Device:
    def __init__(self, name: str, token: str):
        self.name, self.token = name, token
        self.replica = str(uuid.uuid4())
        self.outbox: list[str] = []
        self.made: list[str] = []
        self.seq: dict[str, int] = {}
        self.applied: set[str] = set()
        self.deliveries = Counter()
        self.unacked: set[str] = set()
        self.direct: str | None = None   # a stale address (talks to one server directly)
        self.problems: list[str] = []
        self.refused = Counter()

    def headers(self):
        return {"Authorization": f"Bearer {self.token}"}

    def make(self, n: int):
        for _ in range(n):
            op = str(uuid.uuid4())
            self.made.append(op)
            self.outbox.append(op)

    async def _post(self, base: str, path: str, body: dict):
        async with httpx.AsyncClient(timeout=8, limits=httpx.Limits(max_keepalive_connections=0)) as c:
            return await c.post(f"{base}{API}/business-relay{path}", json=body, headers=self.headers())

    async def register(self, base):
        r = await self._post(base, "/register", {"replica_id": self.replica})
        assert r.status_code == 200, r.text

    async def step(self, gateway_url: str):
        base = self.direct or gateway_url
        try:
            if self.outbox:
                batch = self.outbox[:5]
                r = await self._post(base, "/push", {"replica_id": self.replica, "items": [
                    {"id": op, "kind": "ops", "payload": {"by": self.name, "op": op}} for op in batch]})
                if r.status_code == 200:
                    for it in r.json()["data"]["items"]:
                        old = self.seq.setdefault(it["id"], it["seq"])
                        if old != it["seq"]:
                            self.problems.append(f"{it['id']} got seq {old} then {it['seq']}")
                    done = {it["id"] for it in r.json()["data"]["items"]}
                    self.outbox = [op for op in self.outbox if op not in done]
                else:
                    self.refused[r.status_code] += 1
                    if r.status_code == 503:
                        assert not r.text.startswith("{"), r.text  # offline-like, queue kept
            if self.unacked:
                r = await self._post(base, "/ack", {"replica_id": self.replica, "ids": sorted(self.unacked)[:200]})
                if r.status_code == 200:
                    self.unacked.clear()
                else:
                    self.refused[r.status_code] += 1
            r = await self._post(base, "/pull", {"replica_id": self.replica, "wait": 0})
            if r.status_code == 200:
                for it in r.json()["data"]["items"]:
                    self.deliveries[it["id"]] += 1
                    if it["id"] not in self.applied:       # the app ignores a command id it has
                        self.applied.add(it["id"])
                    self.unacked.add(it["id"])
            else:
                self.refused[r.status_code] += 1
        except httpx.HTTPError:
            self.refused["no-connection"] += 1


# ── the Recovery Center's calls ─────────────────────────────────────────────
class Recovery:
    def __init__(self, token: str):
        self.h = {"Authorization": f"Bearer {token}", "X-Admin-Master-Key": MASTER}

    async def get(self, server: Server) -> dict:
        async with httpx.AsyncClient(timeout=10) as c:
            r = await c.get(f"{server.url}{API}/admin/maintenance/write-freeze", headers=self.h)
            assert r.status_code == 200, r.text
            return r.json()["data"]

    async def post(self, server: Server, body: dict) -> httpx.Response:
        async with httpx.AsyncClient(timeout=10) as c:
            return await c.post(f"{server.url}{API}/admin/maintenance/write-freeze", json=body, headers=self.h)


async def direct_write_refused(server: Server, dev: Device) -> bool:
    """A write sent straight to this server (not via the gateway)."""
    probe = Device("probe", dev.token)
    try:
        r = await probe._post(server.url, "/push", {"replica_id": dev.replica, "items": [
            {"id": str(uuid.uuid4()), "kind": "ops", "payload": {"probe": True}}]})
    except httpx.HTTPError:
        return True
    return r.status_code == 503


def sql(name: str, query: str) -> str:
    r = subprocess.run([str(PG / "psql"), "-h", str(DRILL / name / "socket"), "-U", "root", "-d", "fyona",
                        "-At", "-c", query], capture_output=True, text=True, timeout=60)
    if r.returncode:
        raise RuntimeError(r.stderr)
    return r.stdout.strip()


def ops_count(name: str) -> int:
    return int(sql(name, "SELECT (SELECT count(*) FROM business_relay_ops) + "
                         "(SELECT count(*) FROM business_relay_delivered)"))


def final_backup_into_b() -> None:
    """The final backup of A restored into B's OWN cluster."""
    dump = DRILL / "final.dump"
    subprocess.run([str(PG / "pg_dump"), "-h", str(DRILL / "a" / "socket"), "-U", "root", "-Fc",
                    "-f", str(dump), "fyona"], check=True, timeout=600)
    subprocess.run([str(PG / "dropdb"), "-h", str(DRILL / "b" / "socket"), "-U", "root", "--if-exists", "fyona"],
                   check=True, timeout=120)
    subprocess.run([str(PG / "createdb"), "-h", str(DRILL / "b" / "socket"), "-U", "root", "fyona"],
                   check=True, timeout=120)
    subprocess.run([str(PG / "pg_restore"), "-h", str(DRILL / "b" / "socket"), "-U", "root", "-d", "fyona",
                    "--no-owner", str(dump)], check=True, timeout=600)


async def traffic(devices, gw, rounds: int, new_ops: int = 2):
    for _ in range(rounds):
        for d in RNG.sample(devices, len(devices)):
            if new_ops:
                d.make(RNG.randint(0, new_ops))
            await d.step(gw.url)


async def drain(devices, gw, limit: int = 400):
    for _ in range(limit):
        await traffic(devices, gw, 1, new_ops=0)
        if all(not d.outbox and not d.unacked for d in devices):
            # one more look: nothing left to receive
            await traffic(devices, gw, 1, new_ops=0)
            if all(not d.outbox and not d.unacked for d in devices):
                return
    raise SystemExit("devices did not drain")


async def main() -> None:
    tokens = seed()
    a, b = Server("a"), Server("b")
    await a.start()
    gw = Gateway()
    await gw.start()
    gw.target = a
    rc = Recovery(tokens["admin"])
    devices = [Device(f"phone{i}", tokens["owner"]) for i in (1, 2, 3)]
    for d in devices:
        await d.register(gw.url)
    sa = await rc.get(a)
    say("A:", sa)
    check(sa["verified"] and not sa["frozen"] and sa["owner"] == sa["instance"], "A owns its database and is open")

    say("1) normal work on A (cuts and lost replies)")
    gw.mode = "random"
    await traffic(devices, gw, 15)
    say("   gateway:", dict(gw.stats))

    say("2) failed switch: hold on A, restore to B fails, cancel")
    r = await rc.post(a, {"frozen": True, "hold": True, "max_minutes": 1})
    check(r.status_code == 200 and r.json()["data"]["hold"], "A on hold (switch)")
    held_at = ops_count("a")
    await traffic(devices, gw, 6)
    check(any(d.outbox for d in devices), "work made during the hold stays queued on the devices")
    await a.restart()
    check((await rc.get(a))["hold"], "A still on hold after a crash restart")
    say("   waiting 65 s: the 1-minute timer must not open a switch hold")
    await asyncio.sleep(65)
    check(await direct_write_refused(a, devices[0]), "A still refuses writes after the timer")
    check(ops_count("a") == held_at, "A took no write during the hold")
    # Restore to B fails (B's database is not there) → the Recovery Center cancels.
    restore_failed = False
    try:
        subprocess.run([str(PG / "pg_restore"), "-h", str(DRILL / "b" / "socket"), "-U", "root", "-d", "fyona",
                        str(DRILL / "missing.dump")], check=True, capture_output=True, timeout=60)
    except subprocess.CalledProcessError:
        restore_failed = True
    check(restore_failed, "the restore to B failed (simulated)")
    r = await rc.post(a, {"frozen": False})
    check(r.status_code == 200 and (await rc.get(a))["frozen"], "a plain unfreeze does not lift the switch hold")
    r = await rc.post(a, {"frozen": False, "hold": False})
    check(r.status_code == 200 and not r.json()["data"]["frozen"], "cancel: A open again")
    await drain(devices, gw)
    check(all(not d.outbox for d in devices), "the queued work reached A after the cancel")

    say("3) the real switch")
    gw.mode = "random"
    await traffic(devices, gw, 8)
    r = await rc.post(a, {"frozen": True, "hold": True})
    check(r.status_code == 200, "A on hold")
    # Requests already inside A finish; nothing after the hold.
    await asyncio.sleep(1)
    final_at = ops_count("a")
    await traffic(devices, gw, 5)
    check(ops_count("a") == final_at, "A refuses writes during the switch")
    final_backup_into_b()
    check(ops_count("b") == final_at, f"B restored with A's {final_at} operations")
    await b.start()
    sb = await rc.get(b)
    say("B:", sb)
    check(sb["hold"] and sb["reason"] == "restored" and sb["owner"] == sa["instance"],
          "B starts CLOSED on the restored database (owner = A)")
    check(await direct_write_refused(b, devices[0]), "B refuses writes")
    await b.restart()
    check(await direct_write_refused(b, devices[0]), "B still closed after a crash restart")
    for body, why in (({"frozen": False}, "plain unfreeze"),
                      ({"frozen": False, "hold": False}, "no proof"),
                      ({"frozen": False, "hold": False, "retired_instance": "0" * 24}, "wrong proof"),
                      ({"frozen": False, "hold": False, "retired_instance": sb["instance"]}, "B's own id")):
        r = await rc.post(b, body)
        check(await direct_write_refused(b, devices[0]), f"B stays closed ({why}: HTTP {r.status_code})")
    # Retire A, then crash it and even wipe its state folder.
    r = await rc.post(a, {"frozen": True, "retired": True})
    check(r.status_code == 200 and r.json()["data"]["retired"], "A retired")
    gw.mode = "cut"                        # the cut-over itself: connections drop
    await traffic(devices, gw, 3)
    await a.restart()
    check(await direct_write_refused(a, devices[0]), "A refuses writes after a crash restart")
    a.kill()
    (DRILL / "a" / "state" / "write-freeze.json").unlink()
    await a.start()
    await asyncio.sleep(1)
    check(await direct_write_refused(a, devices[0]), "A still refuses writes after its state file was wiped")
    sa2 = await rc.get(a)
    check(sa2["retired"] and sa2["instance"] == sa["instance"], "A reports retired with its instance id")
    # Open B with the proof.
    r = await rc.post(b, {"frozen": False, "hold": False, "retired_instance": sa2["instance"]})
    check(r.status_code == 200 and not r.json()["data"]["frozen"], "B opened with A's retired instance id")
    await b.restart()
    check(not (await rc.get(b))["frozen"], "B stays open after a restart (it owns the database now)")
    # Traffic moves to B; phone3 keeps A's address for a while.
    devices[2].direct = a.url
    gw.target, gw.mode = b, "random"
    await traffic(devices, gw, 10)
    check(devices[2].refused[503] > 0 and devices[2].outbox, "the stale device was refused by A, work kept")
    devices[2].direct = None
    gw.mode = "normal"
    await drain(devices, gw)
    check(ops_count("a") == final_at, "A took no write after the switch")

    say("4) checks")
    made = [op for d in devices for op in d.made]
    check(len(made) == len(set(made)), f"{len(made)} operations made")
    problems = [p for d in devices for p in d.problems]
    check(not problems, "every operation got ONE sequence number on every answer")
    seqs = sorted(int(x) for x in sql("b", "SELECT seq FROM business_relay_ops UNION ALL "
                                           "SELECT seq FROM business_relay_delivered").split())
    check(seqs == list(range(1, len(made) + 1)), f"B holds sequence 1..{len(made)}: nothing lost, nothing twice")
    for d in devices:
        others = {op for o in devices if o is not d for op in o.made}
        check(d.applied == others, f"{d.name} applied all {len(others)} operations of the others exactly once")
        again = sum(1 for v in d.deliveries.values() if v > 1)
        say(f"   {d.name}: re-deliveries ignored {again}, refused {dict(d.refused)}")
    say("   gateway:", dict(gw.stats))
    say("DRILL PASSED")


if __name__ == "__main__":
    try:
        asyncio.run(main())
    finally:
        subprocess.run(["pkill", "-9", "-f", f"fyona-switchover-drill-server {DRILL}"], capture_output=True)
        out = os.environ.get("DRILL_LOG")
        if out:
            Path(out).write_text("\n".join(LOG) + "\n")
