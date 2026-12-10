#!/usr/bin/env python3
"""FYONA server watch (owner, 03-12): every few minutes, without any paid
service. Health (local, QA, production), services, disk, memory, the daily
backup, and the relay queues (how many operations wait, the oldest one,
devices waiting for a full copy). Writes status.json + a day history, and
sends ONE Telegram message when a problem starts and one when it ends.
No user data is read: only counts and ages."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
import urllib.request
from pathlib import Path

OUT = Path("/var/lib/fyona-monitor")
RUN = Path("/var/lib/private/fyona-directory-qa-enroll/run")
UNITS = ["fyona-directory-qa-enroll", "fyona-directory-qa-tls", "fyona-directory-qa-otp",
         "fyona-qa-webhooks", "fyona-qa-sara-egress"]
URLS = {"api_local": "http://127.0.0.1:18085/api/v1/health/ready",
        "qa_public": "https://qa.fyonacompany.com:18443/api/v1/health",
        "production": "https://api.dssdfs.fun/api/v1/health"}
# Another server (production) names its own services and addresses:
#   FYONA_MONITOR_UNITS="unit-a unit-b"   FYONA_MONITOR_URLS="name=url,name=url"
if os.environ.get("FYONA_MONITOR_UNITS", "").split():
    UNITS = os.environ["FYONA_MONITOR_UNITS"].split()
if os.environ.get("FYONA_MONITOR_URLS", "").strip():
    URLS = dict(pair.split("=", 1) for pair in os.environ["FYONA_MONITOR_URLS"].split(",") if "=" in pair)
PG = "/usr/lib/postgresql/18/bin/psql"


def http(url):
    t = time.monotonic()
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(url, timeout=10) as r:
            return {"ok": r.status == 200, "ms": round(1000 * (time.monotonic() - t))}
    except Exception as e:
        return {"ok": False, "error": type(e).__name__}


def sql(q):
    pid = (RUN / "postgres/data/postmaster.pid").read_text().splitlines()
    r = subprocess.run([PG, "-h", pid[4], "-p", pid[3], "-U", "postgres", "-d", "directory_pilot", "-At",
                        "-c", q], capture_output=True, text=True, timeout=30)
    if r.returncode:
        raise RuntimeError(r.stderr.strip()[:200])
    return r.stdout.strip()


def queues():
    now_us = int(time.time() * 1e6)
    out = {}
    for name, ops, inbox, reps in (("business", "business_relay_ops", "business_relay_inbox",
                                    "business_relay_replicas"),
                                   ("personal", "personal_relay_ops", "personal_relay_inbox",
                                    "personal_relay_replicas")):
        try:
            n, oldest, waiting = sql(f"SELECT (SELECT count(*) FROM {ops}), (SELECT min(created_us) FROM {ops}),"
                                     f" (SELECT count(*) FROM {inbox})").split("|")
            resync, active = sql(f"SELECT count(*) FILTER (WHERE resync_required AND NOT retired),"
                                 f" count(*) FILTER (WHERE NOT retired) FROM {reps}").split("|")
            out[name] = {"ops": int(n), "deliveries_pending": int(waiting),
                         "oldest_hours": round((now_us - int(oldest)) / 3.6e9, 1) if oldest else 0,
                         "devices": int(active), "devices_awaiting_copy": int(resync)}
        except Exception as e:
            out[name] = {"error": str(e)[:120]}
    try:
        out["db_mb"] = round(int(sql("SELECT pg_database_size('directory_pilot')")) / 2**20)
        out["db_connections"] = int(sql("SELECT count(*) FROM pg_stat_activity"))
    except Exception as e:
        out["db_error"] = str(e)[:120]
    return out


def collect():
    s = {"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    s["http"] = {k: http(u) for k, u in URLS.items()}
    s["units"] = {u: subprocess.run(["systemctl", "is-active", u], capture_output=True, text=True).stdout.strip()
                  for u in UNITS}
    du = shutil.disk_usage("/")
    s["disk_used_percent"] = round(100 * du.used / du.total, 1)
    mem = dict(l.split(":", 1) for l in open("/proc/meminfo"))
    s["mem_available_mb"] = int(mem["MemAvailable"].split()[0]) // 1024
    s["load1"] = os.getloadavg()[0]
    try:
        b = json.loads(Path("/var/backups/fyona/status.json").read_text())
        age = (time.time() - time.mktime(time.strptime(b["at"], "%Y%m%dT%H%M%SZ")) + time.timezone) / 3600
        s["backup"] = {"ok": b.get("ok"), "age_hours": round(age, 1), "in_cloud": bool(b.get("r2"))}
    except Exception as e:
        s["backup"] = {"ok": False, "error": type(e).__name__}
    s["relay"] = queues()
    return s


def problems(s):
    p = []
    for k, v in s["http"].items():
        if not v.get("ok"):
            p.append(f"{k} لا يستجيب")
    for u, st in s["units"].items():
        if st != "active":
            p.append(f"الخدمة {u}: {st}")
    if s["disk_used_percent"] >= 92:
        p.append(f"القرص ممتلئ {s['disk_used_percent']}%")
    if s["mem_available_mb"] < 400:
        p.append(f"الذاكرة المتاحة {s['mem_available_mb']} MB")
    b = s["backup"]
    if not b.get("ok") or b.get("age_hours", 99) > 26:
        p.append("النسخ الاحتياطي اليومي للسيرفر لم ينجح خلال 26 ساعة")
    for name in ("business", "personal"):
        q = s["relay"].get(name, {})
        if "error" in q:
            p.append(f"تعذّر قراءة طابور {name}")
        elif q.get("deliveries_pending", 0) > 500_000:
            p.append(f"طابور {name} كبير: {q['deliveries_pending']}")
    return p


def telegram(text):
    cfg = json.loads(Path("/root/.config/fyona-erp/telegram.json").read_text())
    subprocess.run(["curl", "-q", "-4", "-sS", "--max-time", "20", "--config", "-",
                    "--form-string", f"chat_id={cfg['chat_id']}", "--form-string", f"text={text}"],
                   input=f'url="https://api.telegram.org/bot{cfg["bot_token"]}/sendMessage"\n',
                   capture_output=True, text=True)


def main():
    OUT.mkdir(mode=0o700, exist_ok=True)
    s = collect()
    s["problems"] = problems(s)
    (OUT / "status.json").write_text(json.dumps(s, ensure_ascii=False, indent=1))
    hist = OUT / f"history-{s['at'][:10]}.jsonl"
    with hist.open("a") as f:
        f.write(json.dumps(s, ensure_ascii=False) + "\n")
    for old in sorted(OUT.glob("history-*.jsonl"))[:-14]:
        old.unlink()
    state = OUT / "alerting.json"
    before = set(json.loads(state.read_text())) if state.exists() else set()
    now = set(s["problems"])
    if now - before and os.environ.get("FYONA_MONITOR_QUIET") != "1":
        telegram("⚠️ تنبيه سيرفر فيونا\n" + "\n".join(sorted(now - before)))
    if before - now and os.environ.get("FYONA_MONITOR_QUIET") != "1":
        telegram("✅ انحلّت: \n" + "\n".join(sorted(before - now)))
    state.write_text(json.dumps(sorted(now), ensure_ascii=False))
    print(json.dumps({"at": s["at"], "problems": s["problems"], "relay": s["relay"]}, ensure_ascii=False))


if __name__ == "__main__":
    main()
