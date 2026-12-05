"""SQLite state of the gold service (one file: ``<state>/gold.sqlite3``).

Only market data and engine outputs live here. User positions sent to the
advice endpoint are never written anywhere.
"""
from __future__ import annotations

import json
import sqlite3
import time
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS daily (
  date TEXT NOT NULL, source TEXT NOT NULL,
  open REAL, high REAL, low REAL, close REAL NOT NULL, volume REAL,
  PRIMARY KEY (date, source));
CREATE TABLE IF NOT EXISTS intraday (
  interval TEXT NOT NULL, ts INTEGER NOT NULL,
  open REAL, high REAL, low REAL, close REAL NOT NULL, volume REAL,
  PRIMARY KEY (interval, ts));
CREATE TABLE IF NOT EXISTS ticks (ts INTEGER PRIMARY KEY, price REAL NOT NULL, status TEXT);
CREATE TABLE IF NOT EXISTS fx (date TEXT NOT NULL, code TEXT NOT NULL, rate REAL NOT NULL,
  PRIMARY KEY (date, code));
CREATE TABLE IF NOT EXISTS macro (series TEXT NOT NULL, date TEXT NOT NULL, value REAL NOT NULL,
  PRIMARY KEY (series, date));
CREATE TABLE IF NOT EXISTS gdelt (query TEXT NOT NULL, kind TEXT NOT NULL, ts TEXT NOT NULL,
  value REAL NOT NULL, PRIMARY KEY (query, kind, ts));
CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated REAL NOT NULL);
CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, kind TEXT NOT NULL, ts REAL NOT NULL,
  severity TEXT, payload TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS events_ts ON events (ts);
"""


class Store:
    def __init__(self, path: str | Path):
        self.path = str(path)
        Path(self.path).parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(self.path, timeout=30, check_same_thread=False)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=NORMAL")
        self.db.executescript(SCHEMA)
        self.db.commit()

    @classmethod
    def in_state(cls, state_dir: str | Path) -> "Store":
        return cls(Path(state_dir) / "gold.sqlite3")

    def close(self) -> None:
        self.db.close()

    # -- kv ---------------------------------------------------------------
    def put(self, key: str, value) -> None:
        self.db.execute("INSERT OR REPLACE INTO kv VALUES (?,?,?)", (key, json.dumps(value), time.time()))
        self.db.commit()

    def get(self, key: str, default=None):
        row = self.db.execute("SELECT value FROM kv WHERE key=?", (key,)).fetchone()
        return json.loads(row[0]) if row else default

    def get_with_time(self, key: str):
        row = self.db.execute("SELECT value, updated FROM kv WHERE key=?", (key,)).fetchone()
        return (json.loads(row[0]), row[1]) if row else (None, None)

    # -- series -----------------------------------------------------------
    def upsert_daily(self, source: str, rows) -> int:
        rows = [(d, source, o, h, l, c, v) for d, o, h, l, c, v in rows]
        self.db.executemany("INSERT OR REPLACE INTO daily VALUES (?,?,?,?,?,?,?)", rows)
        self.db.commit()
        return len(rows)

    def daily(self, source: str, since: str | None = None) -> list[tuple]:
        q = "SELECT date, open, high, low, close, volume FROM daily WHERE source=?"
        args: list = [source]
        if since:
            q += " AND date>=?"
            args.append(since)
        return self.db.execute(q + " ORDER BY date", args).fetchall()

    def last_daily_date(self, source: str) -> str | None:
        r = self.db.execute("SELECT MAX(date) FROM daily WHERE source=?", (source,)).fetchone()
        return r[0] if r else None

    def upsert_intraday(self, interval: str, rows) -> int:
        rows = [(interval, ts, o, h, l, c, v) for ts, o, h, l, c, v in rows]
        self.db.executemany("INSERT OR REPLACE INTO intraday VALUES (?,?,?,?,?,?,?)", rows)
        self.db.commit()
        return len(rows)

    def intraday(self, interval: str, since_ms: int = 0) -> list[tuple]:
        return self.db.execute(
            "SELECT ts, open, high, low, close, volume FROM intraday WHERE interval=? AND ts>=? ORDER BY ts",
            (interval, since_ms)).fetchall()

    def last_intraday_ts(self, interval: str) -> int | None:
        r = self.db.execute("SELECT MAX(ts) FROM intraday WHERE interval=?", (interval,)).fetchone()
        return r[0] if r else None

    def prune_intraday(self, interval: str, before_ms: int) -> None:
        self.db.execute("DELETE FROM intraday WHERE interval=? AND ts<?", (interval, before_ms))
        self.db.commit()

    def add_tick(self, ts: int, price: float, status: str) -> None:
        self.db.execute("INSERT OR REPLACE INTO ticks VALUES (?,?,?)", (ts, price, status))
        self.db.execute("DELETE FROM ticks WHERE ts<?", (ts - 3 * 86400 * 1000,))
        self.db.commit()

    def ticks(self, since_ms: int) -> list[tuple]:
        return self.db.execute("SELECT ts, price, status FROM ticks WHERE ts>=? ORDER BY ts",
                               (since_ms,)).fetchall()

    def upsert_fx(self, date: str, rates: dict[str, float]) -> None:
        self.db.executemany("INSERT OR REPLACE INTO fx VALUES (?,?,?)",
                            [(date, k, v) for k, v in rates.items()])
        self.db.commit()

    def fx_dates(self) -> set[str]:
        return {r[0] for r in self.db.execute("SELECT DISTINCT date FROM fx")}

    def fx_series(self, code: str) -> list[tuple[str, float]]:
        return self.db.execute("SELECT date, rate FROM fx WHERE code=? ORDER BY date", (code,)).fetchall()

    def upsert_macro(self, series: str, rows) -> None:
        self.db.executemany("INSERT OR REPLACE INTO macro VALUES (?,?,?)", [(series, d, v) for d, v in rows])
        self.db.commit()

    def macro(self, series: str) -> list[tuple[str, float]]:
        return self.db.execute("SELECT date, value FROM macro WHERE series=? ORDER BY date", (series,)).fetchall()

    def upsert_gdelt(self, query: str, kind: str, rows) -> None:
        self.db.executemany("INSERT OR REPLACE INTO gdelt VALUES (?,?,?,?)",
                            [(query, kind, t, v) for t, v in rows])
        self.db.commit()

    def gdelt(self, query: str, kind: str) -> list[tuple[str, float]]:
        return self.db.execute("SELECT ts, value FROM gdelt WHERE query=? AND kind=? ORDER BY ts",
                               (query, kind)).fetchall()

    # -- events -----------------------------------------------------------
    def add_event(self, ev: dict) -> bool:
        cur = self.db.execute("INSERT OR IGNORE INTO events VALUES (?,?,?,?,?)",
                              (ev["id"], ev["kind"], ev["ts"], ev.get("severity"), json.dumps(ev)))
        self.db.commit()
        return cur.rowcount == 1

    def last_event_ts(self, kind: str) -> float | None:
        r = self.db.execute("SELECT MAX(ts) FROM events WHERE kind=?", (kind,)).fetchone()
        return r[0] if r else None

    def events(self, since: float = 0, limit: int = 100) -> list[dict]:
        rows = self.db.execute("SELECT payload FROM events WHERE ts>? ORDER BY ts DESC LIMIT ?",
                               (since, limit)).fetchall()
        return [json.loads(r[0]) for r in rows]
