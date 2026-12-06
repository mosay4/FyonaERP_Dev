#!/usr/bin/env python3
"""Join the red team's findings into one Markdown report (GitHub summary)."""
from __future__ import annotations

import json
import sys
from pathlib import Path


def load(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8") or "null")
    except (OSError, ValueError):
        return None


def main(root: str, *verdicts: str) -> None:
    base = Path(root)
    out = ["# FYONA red team report", ""]
    out += ["| Attack | Result |", "|---|---|"]
    for v in verdicts:
        name, _, result = v.partition("=")
        mark = "✅" if result == "success" else ("⚠️" if result == "skipped" else "❌")
        out.append(f"| {name} | {mark} {result} |")
    out.append("")

    server = load(base / "server-findings" / "server-findings.json") or []
    out.append(f"## Server attack — {len(server)} finding(s)")
    for f in server[:200]:
        out.append(f"- **{f['severity']}** `{f['kind']}` {f['where']} — {f['detail'][:300]}")
    out.append("")

    secrets = load(base / "static-findings" / "secrets.json") or []
    out.append(f"## Secrets in history — {len(secrets)} finding(s)")
    for f in secrets[:100]:
        out.append(f"- `{f.get('RuleID')}` {f.get('File')}:{f.get('StartLine')} (commit {str(f.get('Commit'))[:8]})")
    out.append("")

    deps = load(base / "static-findings" / "deps.json") or {}
    vulns = [(d["name"], d["version"], v["id"], ",".join(v.get("fix_versions") or []))
             for d in deps.get("dependencies", []) for v in d.get("vulns", [])]
    out.append(f"## Vulnerable dependencies — {len(vulns)} finding(s)")
    for name, ver, vid, fix in vulns[:100]:
        out.append(f"- {name} {ver}: {vid} (fixed in {fix or '—'})")
    out.append("")

    bandit = (load(base / "static-findings" / "bandit.json") or {}).get("results", [])
    out.append(f"## Dangerous server code — {len(bandit)} finding(s)")
    for f in bandit[:100]:
        out.append(f"- **{f['issue_severity']}** {f['test_id']} {f['filename']}:{f['line_number']} — {f['issue_text']}")
    out.append("")

    app = load(base / "app-findings" / "app-surface.json") or []
    out.append(f"## App reverse-engineering surface — {len(app)} finding(s)")
    for f in app:
        tag = " (known, scheduled)" if f.get("accepted") else ""
        out.append(f"- **{f['severity']}** `{f['kind']}` {f['where']} — {f['detail']}{tag}")
    out.append("")

    osv = load(base / "osv-findings" / "osv.json") or {}
    hits = [(p["package"]["name"], p["package"]["version"], v["id"])
            for r in osv.get("results", []) for p in r.get("packages", [])
            for v in p.get("vulnerabilities", [])]
    out.append(f"## Known-vulnerable app packages (OSV) — {len(hits)} finding(s)")
    out += [f"- {n} {ver}: {vid}" for n, ver, vid in hits[:100]]
    out.append("")

    for title, path in (("Firebase from the outside", "firebase-findings/firebase.json"),
                        ("Android release binary", "android-findings/android-binary.json"),
                        ("iOS release binary", "ios-findings/ios-binary.json"),
                        ("Windows release binary", "windows-findings/windows-binary.json")):
        found = (load(base / path) or {}).get("findings", [])
        out.append(f"## {title} — {len(found)} finding(s)")
        out += [f"- **{f['severity']}** `{f['kind']}` {f['where']} — {f['detail']}" for f in found]
        out.append("")

    device = base / "android-findings" / "android-device.txt"
    if device.exists():
        out.append("## Android device attack (emulator: offline, debugger, deep links, crash storm)")
        out += ["    " + line for line in device.read_text(encoding="utf-8").splitlines()[:60]]
    print("\n".join(out))


if __name__ == "__main__":
    main(*sys.argv[1:])
