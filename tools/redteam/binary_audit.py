#!/usr/bin/env python3
"""Red team: reverse-engineer a BUILT FYONA app (security round 06-12).

    binary_audit.py android <app.apk>
    binary_audit.py ios     <Runner.app>
    binary_audit.py windows <build/windows/x64/runner/Release>

What an attacker who downloads the app gets (OWASP MASVS-CODE/RESILIENCE/
STORAGE/NETWORK, MASTG static analysis):
* obfuscation proof: FYONA's own class names must not be readable in the
  compiled Dart code (they are in a non-obfuscated build — checked 06-12);
* no private keys, service accounts, live payment keys or server secrets;
* Android: not debuggable, no adb backup of the local ledger, no cleartext;
* iOS: App Transport Security not disabled.
Prints JSON; exits 1 on any critical/high finding.
"""
from __future__ import annotations

import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

# Readable in every non-obfuscated build (verified on the 06-12c APK).
OWN_CLASSES = ["HelpDetector", "RemoteBusinessReset", "BusinessResetDialog",
               "MerchantApi", "DirectoryDatabase", "BusinessLedger", "PeerStore",
               "PeerSealedBox"]
SECRETS = re.compile(
    rb"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----[A-Za-z0-9+/=\r\n]{40}"
    rb"|\"type\"\s*:\s*\"service_account\""
    rb"|sk_live_[0-9A-Za-z]{16,}|rk_live_[0-9A-Za-z]{16,}|whsec_[0-9A-Za-z]{20,}"
    rb"|AKIA[0-9A-Z]{16}"
    rb"|JWT_SECRET_KEY\s*=\s*[^\s\"']{8,}|SMS_API_KEY\s*=\s*[^\s\"']{8,}"
    rb"|xox[baprs]-[0-9A-Za-z-]{10,}|ghp_[0-9A-Za-z]{30,}")
FINDINGS: list[dict] = []


def add(severity, kind, where, detail):
    FINDINGS.append({"severity": severity, "kind": kind, "where": str(where), "detail": detail})


def obfuscated(snapshot: Path):
    if not snapshot.exists():
        return add("high", "obfuscation", snapshot, "compiled Dart code not found")
    # A class name anywhere in the code, as a whole identifier (an embedded
    # "HelpDetector._x" counts; a longer literal like "BusinessLedgerAction"
    # does not: obfuscation renames code, never string literals).
    data = snapshot.read_bytes()
    found = sorted(c for c in OWN_CLASSES
                   if re.search(rb"(?<![A-Za-z0-9_$])" + c.encode() + rb"(?![A-Za-z0-9_$])", data))
    if found:
        add("high", "obfuscation", snapshot,
            f"FYONA class names readable (build not obfuscated): {', '.join(found)}")


def secrets(root: Path):
    for p in root.rglob("*"):
        if not p.is_file() or p.stat().st_size > 200 * 1024 * 1024:
            continue
        hit = SECRETS.search(p.read_bytes())
        if hit:
            add("critical", "secret", p.relative_to(root),
                f"secret-like value inside the shipped app: {hit.group()[:24]!r}…")


def android(apk: Path):
    work = Path(tempfile.mkdtemp())
    with zipfile.ZipFile(apk) as z:
        z.extractall(work)
    for so in sorted(work.glob("lib/*/libapp.so")):
        obfuscated(so)
    secrets(work)
    home = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or "/nonexistent")
    tools = sorted(home.glob("build-tools/*/aapt2"))
    if tools:
        tree = subprocess.run([str(tools[-1]), "dump", "xmltree", "--file", "AndroidManifest.xml", str(apk)],
                              capture_output=True, text=True).stdout
        if re.search(r"debuggable\(0x[0-9a-f]+\)=\(type 0x12\)0xffffffff", tree):
            add("critical", "android", "AndroidManifest.xml", "release APK is debuggable")
        if re.search(r"allowBackup\(0x[0-9a-f]+\)=\(type 0x12\)0xffffffff", tree):
            add("high", "android", "AndroidManifest.xml", "adb backup allowed (local ledger copyable)")
        if re.search(r"usesCleartextTraffic\(0x[0-9a-f]+\)=\(type 0x12\)0xffffffff", tree):
            add("high", "android", "AndroidManifest.xml", "cleartext HTTP allowed")
    else:
        add("medium", "android", apk, "aapt2 not available: manifest not inspected")
    shutil.rmtree(work, ignore_errors=True)


def ios(app: Path):
    obfuscated(app / "Frameworks/App.framework/App")
    secrets(app)
    info = plistlib.loads((app / "Info.plist").read_bytes())
    ats = info.get("NSAppTransportSecurity") or {}
    if ats.get("NSAllowsArbitraryLoads"):
        add("high", "ios", "Info.plist", "App Transport Security disabled (NSAllowsArbitraryLoads)")
    for domain, cfg in (ats.get("NSExceptionDomains") or {}).items():
        if cfg.get("NSExceptionAllowsInsecureHTTPLoads") and domain not in ("localhost", "127.0.0.1"):
            add("high", "ios", "Info.plist", f"cleartext HTTP allowed for {domain}")


def windows(release: Path):
    obfuscated(release / "data/app.so")
    secrets(release)


def main():
    kind, target = sys.argv[1], Path(sys.argv[2])
    {"android": android, "ios": ios, "windows": windows}[kind](target)
    print(json.dumps({"target": kind, "findings": FINDINGS}, ensure_ascii=False, indent=1))
    return 1 if any(f["severity"] in ("critical", "high") for f in FINDINGS) else 0


if __name__ == "__main__":
    sys.exit(main())
