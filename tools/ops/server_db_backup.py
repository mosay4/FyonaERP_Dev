#!/usr/bin/env python3
"""FYONA server disaster backup (owner, 03-12): the server database and the
runtime secrets (backup master key, JWT secret, provider keys) in ONE file,
encrypted with AES-256 (gpg, passphrase kept offline by the owner), kept on
this machine and copied to Cloudflare R2 (ops/server-backups/). Every run
proves the copy: it is decrypted and loaded into a throw-away PostgreSQL,
and the tables and accounts are counted. The result goes to status.json for
monitoring. No user ledger is involved (ledgers live on the devices).

Run as root (the service database socket sits in a 0700 directory):
  server_db_backup.py --socket DIR --port N --secrets DIR --pass-file F
      --out /var/backups/fyona [--r2-env FILE --backend DIR]
"""
from __future__ import annotations

import argparse
import asyncio
import datetime as dt
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

# Each server keeps its copies in its own folder of the bucket (the test
# server and production share the bucket): FYONA_BACKUP_R2_PREFIX.
R2_PREFIX = os.environ.get("FYONA_BACKUP_R2_PREFIX", "ops/server-backups/").strip("/") + "/"

PG = Path(os.environ.get("FYONA_PG_BIN", "/usr/lib/postgresql/18/bin"))
SECRET_NAMES = ("backup-master-key", "jwt-secret", "cloudflare.env", "auth-providers.env",
                "apple-authkey.p8", "stripe.env", "db-password", "deepseek-key", "fixture.json")


def _run(cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


def dump(socket: str, port: int) -> bytes:
    return _run([str(PG / "pg_dumpall"), "-h", socket, "-p", str(port), "-U", "postgres"],
                capture_output=True).stdout


def bundle(sql: bytes, secrets: Path | None, stamp: str) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        def add(name: str, data: bytes):
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), 0o600
            tar.addfile(info, io.BytesIO(data))
        add("database.sql", sql)
        if secrets:
            for n in SECRET_NAMES:
                p = secrets / n
                if p.is_file():
                    add(f"secrets/{n}", p.read_bytes())
        add("INFO.txt", (f"FYONA server backup {stamp}\nrestore: gpg -d FILE | tar -xz ;"
                         f" psql -U postgres -f database.sql\n").encode())
    return buf.getvalue()


def encrypt(data: bytes, pass_file: str) -> bytes:
    return _run(["gpg", "--batch", "--quiet", "--yes", "--pinentry-mode", "loopback", "--passphrase-file",
                 pass_file, "--symmetric", "--cipher-algo", "AES256", "--compress-algo", "none", "-o", "-"],
                input=data, capture_output=True).stdout


def decrypt(data: bytes, pass_file: str) -> bytes:
    return _run(["gpg", "--batch", "--quiet", "--pinentry-mode", "loopback", "--passphrase-file", pass_file,
                 "-d", "-o", "-"], input=data, capture_output=True).stdout


def restore_test(blob: bytes, pass_file: str) -> dict:
    """Decrypt, unpack and load into a throw-away cluster; count what came back."""
    with tarfile.open(fileobj=io.BytesIO(decrypt(blob, pass_file)), mode="r:gz") as tar:
        sql = tar.extractfile("database.sql").read()
        secret_files = sorted(m.name for m in tar.getmembers() if m.name.startswith("secrets/"))
    tmp = Path(tempfile.mkdtemp(prefix="fyona-restore-test-", dir="/var/tmp"))
    try:
        os.chmod(tmp, 0o700)
        shutil.chown(tmp, "postgres", "postgres")
        as_pg = ["runuser", "-u", "postgres", "--"]
        (tmp / "d.sql").write_bytes(sql)
        shutil.chown(tmp / "d.sql", "postgres", "postgres")
        _run([*as_pg, str(PG / "initdb"), "-D", str(tmp / "data"), "-U", "postgres", "-A", "trust"],
             capture_output=True)
        port = 47000 + os.getpid() % 900
        _run([*as_pg, str(PG / "pg_ctl"), "-D", str(tmp / "data"), "-o",
              f"-p {port} -k {tmp} -c listen_addresses=''", "-l", str(tmp / "log"), "-w", "start"],
             capture_output=True)
        try:
            psql = [*as_pg, str(PG / "psql"), "-h", str(tmp), "-p", str(port), "-U", "postgres", "-At"]
            load = subprocess.run([*psql, "-q", "-f", str(tmp / "d.sql")], capture_output=True, text=True)
            errors = [l for l in load.stderr.splitlines() if "ERROR" in l and "already exists" not in l]
            dbs = _run([*psql, "-c", "select datname from pg_database where not datistemplate"
                        " and datname<>'postgres'"], capture_output=True, text=True).stdout.split()
            counts = {}
            for db in dbs:
                tables = int(_run([*psql, "-d", db, "-c", "select count(*) from information_schema.tables"
                                   " where table_schema='public'"], capture_output=True, text=True).stdout)
                users = subprocess.run([*psql, "-d", db, "-c", "select count(*) from users"],
                                       capture_output=True, text=True).stdout.strip()
                counts[db] = {"tables": tables, "users": int(users) if users.isdigit() else None}
        finally:
            subprocess.run([*as_pg, str(PG / "pg_ctl"), "-D", str(tmp / "data"), "-m", "fast", "-w", "stop"],
                           capture_output=True)
        return {"ok": not errors and any(c["tables"] > 0 for c in counts.values()),
                "databases": counts, "errors": errors[:5], "secrets": secret_files}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


async def to_r2(blob: bytes, key: str, env_file: str, backend: str, keep_days: int) -> dict:
    sys.path.insert(0, backend)
    from app.core import r2  # noqa: E402  (signing only, no SDK)
    env = {}
    for line in Path(env_file).read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip().strip('"')
    cfg = r2.R2Config.from_env(env)
    await r2.put(cfg, key, blob)
    size = await r2.head(cfg, key)
    if size != len(blob):
        raise RuntimeError("R2 copy size mismatch")
    cutoff = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=keep_days)).strftime("%Y%m%d")
    old = [k for k, _ in await r2.list_prefix(cfg, R2_PREFIX)
           if k.rsplit("/", 1)[-1][:8].isdigit() and k.rsplit("/", 1)[-1][:8] < cutoff]
    if old:
        await r2.delete_many(cfg, old)
    return {"key": key, "size": size, "pruned": len(old)}


def main() -> int:
    a = argparse.ArgumentParser()
    a.add_argument("--socket", required=True)
    a.add_argument("--port", type=int, required=True)
    a.add_argument("--secrets")
    a.add_argument("--pass-file", required=True)
    a.add_argument("--out", default="/var/backups/fyona")
    a.add_argument("--keep-local", type=int, default=14)
    a.add_argument("--keep-remote-days", type=int, default=35)
    a.add_argument("--r2-env")
    a.add_argument("--backend")
    o = a.parse_args()
    os.umask(0o077)
    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out = Path(o.out)
    out.mkdir(parents=True, exist_ok=True)
    os.chmod(out, 0o700)
    status = {"at": stamp, "ok": False}
    try:
        blob = encrypt(bundle(dump(o.socket, o.port), Path(o.secrets) if o.secrets else None, stamp), o.pass_file)
        f = out / f"{stamp}.fyona-server.tar.gz.gpg"
        f.write_bytes(blob)
        status.update(file=str(f), bytes=len(blob), sha256=hashlib.sha256(blob).hexdigest())
        status["restore_test"] = restore_test(blob, o.pass_file)
        if o.r2_env and o.backend:
            status["r2"] = asyncio.run(to_r2(blob, f"{R2_PREFIX}{f.name}", o.r2_env, o.backend,
                                              o.keep_remote_days))
        for old in sorted(out.glob("*.fyona-server.tar.gz.gpg"))[:-o.keep_local]:
            old.unlink()
        status["ok"] = status["restore_test"]["ok"] and (not o.r2_env or "r2" in status)
    except Exception as e:  # recorded for monitoring, never the secrets
        status["error"] = f"{type(e).__name__}: {str(e)[:300]}"
    (out / "status.json").write_text(json.dumps(status, indent=1))
    print(json.dumps({k: status.get(k) for k in ("at", "ok", "bytes", "error")}))
    return 0 if status["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
