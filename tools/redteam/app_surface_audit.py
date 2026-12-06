#!/usr/bin/env python3
"""Red team: what a reverse engineer gets from the shipped app (owner 06-12).

Checks the source of the Android/iOS/Windows apps for what makes cloning,
tampering or data theft easy: debuggable or backup-able builds, cleartext
traffic, exported components without permission, release builds without
R8/obfuscation, private keys or server secrets inside the app, and signing
keys committed to the repository. Prints a JSON report; exit 1 on any
critical/high finding.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FINDINGS: list[dict] = []


def add(severity, kind, where, detail):
    FINDINGS.append({"severity": severity, "kind": kind, "where": str(where), "detail": detail})


def tracked() -> list[Path]:
    out = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return [ROOT / line for line in out.splitlines() if line]


def android():
    manifest = ROOT / "android/app/src/main/AndroidManifest.xml"
    if not manifest.exists():
        return add("high", "android", manifest, "AndroidManifest.xml missing")
    text = manifest.read_text(encoding="utf-8")
    if re.search(r'android:debuggable="true"', text):
        add("critical", "android", manifest, "release manifest is debuggable")
    if not re.search(r'android:allowBackup="false"', text):
        add("high", "android", manifest, "allowBackup is not false: adb backup copies the local ledger")
    if re.search(r'android:usesCleartextTraffic="true"', text):
        add("high", "android", manifest, "cleartext (http) traffic allowed")
    for m in re.finditer(r"<(activity|service|receiver|provider)\b[^>]*>", text, re.S):
        tag = m.group(0)
        if 'android:exported="true"' in tag and "android:permission" not in tag:
            name = re.search(r'android:name="([^"]+)"', tag)
            body = text[m.end(): text.find(f"</{m.group(1)}>", m.end())] if f"</{m.group(1)}>" in text[m.end():] else ""
            launcher = "android.intent.category.LAUNCHER" in body
            push = "com.google.firebase.MESSAGING_EVENT" in body
            boot = "BOOT_COMPLETED" in body or "LOCKED_BOOT_COMPLETED" in body
            if not (launcher or push or boot):
                add("medium", "android", manifest,
                    f"exported {m.group(1)} without permission: {name.group(1) if name else '?'}")
    nsc = ROOT / "android/app/src/main/res/xml/network_security_config.xml"
    if nsc.exists() and re.search(r'cleartextTrafficPermitted="true"', nsc.read_text(encoding="utf-8")):
        add("high", "android", nsc, "network security config permits cleartext")
    gradle = next((p for p in (ROOT / "android/app/build.gradle.kts", ROOT / "android/app/build.gradle") if p.exists()), None)
    if gradle:
        g = gradle.read_text(encoding="utf-8")
        release = g[g.find("release"):] if "release" in g else ""
        if not re.search(r"isMinifyEnabled\s*=\s*(true|!\s*\w+)|minifyEnabled\s+true", release):
            add("high", "android", gradle, "release build without R8 minify (class names readable)")


def ios():
    plist = ROOT / "ios/Runner/Info.plist"
    if plist.exists():
        t = plist.read_text(encoding="utf-8")
        if re.search(r"<key>NSAllowsArbitraryLoads</key>\s*<true/>", t):
            add("high", "ios", plist, "ATS disabled (NSAllowsArbitraryLoads)")


def release_obfuscation():
    places = [p for p in tracked() if p.suffix in (".sh", ".yml", ".yaml", ".ps1")
              and ("release" in p.name or "testflight" in p.name or "candidate" in p.name)]
    for p in places:
        t = p.read_text(encoding="utf-8", errors="ignore")
        if "flutter build" in t and ("apk" in t or "ipa" in t or "appbundle" in t or "build ios" in t):
            if "--obfuscate" not in t or "--split-debug-info" not in t:
                add("high", "obfuscation", p.relative_to(ROOT),
                    "release build without --obfuscate --split-debug-info (Dart symbols readable)")


SECRET_PATTERNS = [
    ("critical", "private key", re.compile(r"-----BEGIN (RSA |EC |OPENSSH |)PRIVATE KEY-----")),
    ("critical", "service account", re.compile(r'"type"\s*:\s*"service_account"')),
    ("high", "stripe secret", re.compile(r"\bsk_(live|test)_[0-9a-zA-Z]{16,}")),
    ("high", "aws key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("high", "slack/telegram token", re.compile(r"\b(xox[baprs]-[0-9A-Za-z-]{10,}|\d{8,10}:AA[0-9A-Za-z_-]{30,})")),
    ("high", "generic secret", re.compile(r"(?i)(secret|api[_-]?key|password)\s*[:=]\s*['\"][A-Za-z0-9/+_\-]{24,}['\"]")),
]
APP_DIRS = ("lib/", "assets/", "android/", "ios/", "windows/", "macos/", "web/")
SKIP_SUFFIX = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".ttf", ".otf", ".jar", ".so", ".a",
               ".ico", ".mp3", ".wav", ".mp4", ".pdf", ".zip", ".keystore", ".jks", ".p12")


def obfuscation_hazards():
    """Release builds are obfuscated: comparing class names read at run time
    silently stops matching. Test-only binding checks are tolerated."""
    pat = re.compile(r"runtimeType\.toString\(\)\s*(==|\.contains|\.startsWith|\.endsWith)")
    for p in (ROOT / "lib").rglob("*.dart"):
        for no, line in enumerate(p.read_text(encoding="utf-8", errors="ignore").splitlines(), 1):
            if not pat.search(line):
                continue
            # Test-binding checks: a full binding name cannot collide with an
            # obfuscated name; a short fragment ("Test") can, unless the
            # release build is excluded (kReleaseMode).
            if "TestWidgetsFlutterBinding" in line or "kReleaseMode" in line:
                continue
            if "Test" in line:
                add("medium", "obfuscation", f"{p.relative_to(ROOT)}:{no}",
                    "test detection by a short class-name fragment; guard with kReleaseMode")
            else:
                add("high", "obfuscation", f"{p.relative_to(ROOT)}:{no}",
                    "logic depends on a class name; breaks in the obfuscated release")


def secrets():
    for p in tracked():
        rel = str(p.relative_to(ROOT))
        if p.suffix.lower() in (".jks", ".keystore", ".p12", ".p8", ".key") or p.name in ("key.properties",):
            add("critical", "signing key", rel, "signing key / private key file committed")
            continue
        if p.suffix.lower() == ".pem" and "PRIVATE KEY" in p.read_text(encoding="utf-8", errors="ignore"):
            add("critical", "signing key", rel, "private key committed")
            continue
        if not rel.startswith(APP_DIRS) or p.suffix.lower() in SKIP_SUFFIX or not p.is_file():
            continue
        try:
            text = p.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for severity, name, rx in SECRET_PATTERNS:
            m = rx.search(text)
            if m:
                line = text[: m.start()].count("\n") + 1
                add(severity, "secret in app", f"{rel}:{line}", f"{name} shipped inside the app")


def main():
    android(); ios(); release_obfuscation(); obfuscation_hazards(); secrets()
    # Known and scheduled (each with its reason) — tools/redteam/accepted.json.
    accepted = json.loads((ROOT / "tools/redteam/accepted.json").read_text(encoding="utf-8"))
    def known(f):
        return any(a["kind"] == f["kind"] and a["where"] in f["where"] for a in accepted)
    for f in FINDINGS:
        f["where"] = f["where"].replace(str(ROOT) + "/", "")
        f["accepted"] = known(f)
    print(json.dumps(FINDINGS, ensure_ascii=False, indent=1))
    bad = [f for f in FINDINGS if f["severity"] in ("critical", "high") and not f["accepted"]]
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
