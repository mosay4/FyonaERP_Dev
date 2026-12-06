#!/usr/bin/env python3
"""Red team: Firebase as an outsider sees it (security round 06-12).

Every Firebase API key ships inside the app (that is by design — it is an
identifier, not a secret). What protects the project is what the key can
reach. With only the public configuration, anonymously, this probe tries:
* Cloud Storage buckets: listing/reading files;
* Realtime Database: reading the root;
* Firestore: reading documents;
* key restriction: using the Android/iOS key outside the app.
Read-only requests only; nothing is created. Prints JSON; exit 1 on any
critical/high finding (open data). An unrestricted key is reported as
medium (owner action in Google Cloud), see the security report.
"""
from __future__ import annotations

import json
import plistlib
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FINDINGS: list[dict] = []


def add(severity, kind, where, detail):
    FINDINGS.append({"severity": severity, "kind": kind, "where": where, "detail": detail})


def get(url: str, headers: dict | None = None) -> tuple[int, str]:
    req = urllib.request.Request(url, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, r.read(400).decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read(400).decode("utf-8", "replace")
    except Exception as e:  # network
        return 0, str(e)


def main() -> int:
    android = json.loads((ROOT / "android/app/google-services.json").read_text())
    project = android["project_info"]["project_id"]
    buckets = {android["project_info"].get("storage_bucket"), f"{project}.appspot.com"}
    keys = {k["current_key"] for c in android["client"] for k in c.get("api_key", [])}
    plist = ROOT / "ios/Runner/GoogleService-Info.plist"
    if plist.exists():
        info = plistlib.loads(plist.read_bytes())
        keys.add(info.get("API_KEY"))
        buckets.add(info.get("STORAGE_BUCKET"))
    keys.discard(None)
    buckets.discard(None)

    for b in sorted(buckets):
        code, body = get(f"https://firebasestorage.googleapis.com/v0/b/{b}/o")
        if code == 200:
            add("critical", "storage", b, "anonymous listing of the storage bucket works")
    for url in (f"https://{project}-default-rtdb.firebaseio.com/.json?shallow=true",
                f"https://{project}.firebaseio.com/.json?shallow=true"):
        code, body = get(url)
        if code == 200 and body.strip() not in ("null", ""):
            add("critical", "rtdb", url, "anonymous read of the Realtime Database works")
    for key in sorted(keys):
        code, _ = get(f"https://firestore.googleapis.com/v1/projects/{project}/databases/(default)/documents/users?key={key}")
        if code == 200:
            add("critical", "firestore", project, "anonymous Firestore read works")
        code, _ = get(f"https://www.googleapis.com/identitytoolkit/v3/relyingparty/getProjectConfig?key={key}")
        if code == 200:
            add("medium", "api-key", key[:10] + "…",
                "key usable outside the app (no Android/iOS app restriction in Google Cloud)")
    print(json.dumps({"project": project, "findings": FINDINGS}, indent=1))
    return 1 if any(f["severity"] in ("critical", "high") for f in FINDINGS) else 0


if __name__ == "__main__":
    sys.exit(main())
