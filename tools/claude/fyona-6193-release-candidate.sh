#!/usr/bin/env bash
set -euo pipefail
umask 077
arch="${1:?arm64 or x64}"
proof="${2:?private evidence folder}"
reference="${3:?reference APK: ../reference-apk/FYONA-reference-rebuilt-d058a18-ARM64.apk}"
test -d "$proof"
# The original reference (APK from Telegram 1244, 8a2aeeb4…) was deleted on
# 08-12 by a disk clean-up; no copy existed anywhere. Owner 08-12g: rebuilt
# from the approved baseline d058a18 (same manifest as 1244: no
# RecognitionService entry, READ_MEDIA_* present, same signer d5cf41c2…).
# Verified with the UNCHANGED contract below: 0812e (df70da08…, which passed
# it against the original) passes against the rebuild; the 03-12 build with
# the removed media permissions is rejected. Proof:
# ../verification/ref-rebuild-d058a18/.
test "$(sha256sum "$reference" | cut -d' ' -f1)" = be0bda961aea2832a0ea7ee6af2ce401ecf46c948d480fe4092053735c5a59d5
export ANDROID_HOME=/opt/fyona/android-sdk ANDROID_SDK_ROOT=/opt/fyona/android-sdk
export JAVA_HOME=/opt/fyona/java17 TMPDIR=/tmp/opencode
export PATH="/opt/fyona/flutter/bin:$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$PATH"
export FYONA_DIRECTORY_PILOT_APK=1 FYONA_LOCAL_ANDROID_SIGNING=1
unset FYONA_QUICK_TEST_APK
if [[ "${FYONA_DIAGNOSTIC_X64:-0}" == 1 ]]; then
  test "$arch" = x64
  export FYONA_QUICK_TEST_APK=1
  printf '%s\n' 'Emulator-only diagnostic build: R8/resource shrinking disabled. Not a delivery candidate.'
fi
case "$arch" in
  arm64)
    export FYONA_DIRECTORY_PILOT_HTTPS=1
    unset FYONA_DIRECTORY_PILOT_EMULATOR
    # The production hand-over build passes its address (as build_play_aab.sh
    # does); the default stays the test server.
    base="${FYONA_SERVER_BASE:-https://qa.fyonacompany.com:18443/api/v1}"
    case "$base" in https://*.fyonacompany.com/api/v1|https://*.fyonacompany.com:*/api/v1) ;; *) echo "refused server address: $base"; exit 1;; esac
    ;;
  x64)
    export FYONA_DIRECTORY_PILOT_EMULATOR=1
    unset FYONA_DIRECTORY_PILOT_HTTPS
    # The twin used for the update and DEX contract must expose the same
    # Android manifest as the phone artifact: same cleartext decision.
    if [[ "${FYONA_TWIN_HTTPS:-0}" == 1 ]]; then
      export FYONA_DIRECTORY_PILOT_HTTPS=1
      base=https://qa.fyonacompany.com:18443/api/v1
    else
      base=http://127.0.0.1:18083/api/v1
    fi
    ;;
  *) exit 2 ;;
esac
artifact="$proof/FYONA-1.4.133-6193-internal-$arch.apk"
test ! -e "$artifact"
fingerprint() {
  python3 -B - <<'PY'
import hashlib
from pathlib import Path
paths = [p for root in map(Path, ("lib", "assets", "android/app/src"))
         for p in root.rglob("*") if p.is_file()]
paths += [Path(p) for p in ("pubspec.yaml", "pubspec.lock", "android/app/build.gradle.kts",
                           "android/settings.gradle.kts", "android/gradle.properties",
                           "android/app/proguard-rules.pro",
                           "android/app/google-services.json")]
for p in sorted(paths):
    with p.open("rb") as stream:
        print(hashlib.file_digest(stream, "sha256").hexdigest(), p.as_posix())
PY
}
fingerprint > "$proof/source-$arch.before"
sha256sum "$proof/source-$arch.before"
# Security round 06-12: Dart code is obfuscated; the symbols needed to read
# crash stacks stay in the proof folder (never shipped, never committed).
flutter build apk --release --no-pub --target-platform "android-$arch" \
  --obfuscate --split-debug-info="$proof/symbols-$arch" \
  --dart-define=FYONA_DIRECTORY_PILOT=true --dart-define=FYONA_DIRECTORY_PILOT_SIGNUP=true \
  --dart-define="FYONA_DIRECTORY_SETUP_URL=$base" \
  --dart-define=FYONA_BUSINESS_LEDGER_QA=true --dart-define=FYONA_BUSINESS_CASH_RELAY_QA=true \
  --dart-define=FYONA_BUSINESS_EMPLOYEE_FINANCE_QA=true \
  --dart-define=FYONA_DIRECTORY_ACCOUNT=b722efef-8a1c-4830-885b-3ad90492e837 \
  --dart-define=FYONA_DIRECTORY_ORG=0f683120-9e30-4876-ac15-6dd2decafaa6 \
  --dart-define=FYONA_DIRECTORY_BRANCH=da2e39ff-3990-4c16-863d-293fb902b93d
fingerprint > "$proof/source-$arch.after"
cmp "$proof/source-$arch.before" "$proof/source-$arch.after"
if [[ "${FYONA_QUICK_TEST_APK:-0}" != 1 ]]; then
  test -s build/app/outputs/mapping/release/mapping.txt
fi
apk=build/app/outputs/flutter-apk/app-release.apk
build_tools="$ANDROID_HOME/build-tools/36.0.0"
python3 -B - "$apk" "$reference" "$arch" "$build_tools" <<'PY'
from pathlib import Path
from subprocess import check_output
from zipfile import ZipFile
import sys
apk, reference, arch, bt = sys.argv[1:]
aapt, sig = f"{bt}/aapt", f"{bt}/apksigner"
badges = lambda p: check_output([aapt, "dump", "badging", p], text=True)
expected = "package: name='com.fyona.erp.fyona_flutter.directorypilot' versionCode='6193' versionName='1.4.133'"
assert badges(apk).startswith(expected) and badges(reference).startswith(expected)
info = check_output([sig, "verify", "--print-certs", apk], text=True)
assert "certificate SHA-256 digest: d5cf41c2a4d13c12b85571bfbf7ed4541ba93c302036394731940504de59cb7e" in info
abi = {"arm64": "arm64-v8a", "x64": "x86_64"}[arch]
libs = {"libapp.so", "libflutter.so", "libsqlcipher.so"}
with ZipFile(apk) as new, ZipFile(reference) as old:
    assert new.testzip() is None
    assert {entry for entry in new.namelist() if entry.startswith("lib/")
            and entry.rsplit("/", 1)[-1] in libs} == {f"lib/{abi}/{name}" for name in libs}
    code = new.read(f"lib/{abi}/libapp.so")
    assert b"/business/employee-finance" in code
    assert b"api.jeetak-lounge.com" not in code
    if arch == "arm64":
        # Manifest contract: identical to the reference except the ONE approved
        # addition (owner, round 20): the speech RecognitionService <queries>
        # entry Sara's on-phone voice needs on Android 11+.
        if new.read("AndroidManifest.xml") != old.read("AndroidManifest.xml"):
            import difflib, re
            # Resource IDs (=@0x7f…) renumber when any resource is added (e.g.
            # strings generated from google-services.json); what they resolve
            # to is checked below through the badging labels.
            tree = lambda p: [re.sub(r"=@0x7f[0-9a-f]{6}", "=@res",
                                     re.sub(r"\(line=\d+\)", "", l)).rstrip() for l in
                              check_output([aapt, "dump", "xmltree", p, "AndroidManifest.xml"],
                                           text=True).splitlines()]
            labels = lambda p: sorted(l for l in badges(p).splitlines()
                                      if l.startswith("application-label"))
            assert labels(apk) == labels(reference), (labels(apk), labels(reference))
            diff = [l for l in difflib.ndiff(tree(reference), tree(apk)) if l[:2] in ("+ ", "- ")]
            # Approved additions only (owner): the speech RecognitionService
            # <queries> entry (round 20) and neverForLocation on BLUETOOTH_SCAN
            # (Print Center, round 22: printer discovery without location).
            # Approved removal (owner, 04-12, Google Play photo/video policy):
            # READ_MEDIA_* gone and WRITE_EXTERNAL_STORAGE capped at API 28.
            allowed = re.compile(r'^\+ \s*(E: intent|E: action|A: android:name\(0x01010003\)="android\.speech\.RecognitionService".*|A: android:usesPermissionFlags\(0x[0-9a-f]+\)=\(type 0x11\)0x10000|A: android:maxSdkVersion\(0x01010271\)=\(type 0x10\)0x1c)$'
                                 r'|^- \s*(E: uses-permission|A: android:name\(0x01010003\)="android\.permission\.READ_MEDIA_(IMAGES|VIDEO|AUDIO|VISUAL_USER_SELECTED)".*)$')
            bad = [l for l in diff if not allowed.match(l)]
            assert not bad and any("RecognitionService" in l for l in diff), bad[:10]
        perms = lambda p: set(check_output([aapt, "dump", "permissions", p], text=True).splitlines())
        media = {f"uses-permission: name='android.permission.READ_MEDIA_{k}'"
                 for k in ("IMAGES", "VIDEO", "AUDIO", "VISUAL_USER_SELECTED")}
        write = "uses-permission: name='android.permission.WRITE_EXTERNAL_STORAGE'"
        expected_perms = (perms(reference) - media - {write}) | (
            {write + " maxSdkVersion='28'"} if write in perms(reference) else set())
        assert perms(apk) == expected_perms, (perms(apk) ^ expected_perms)
        assert not any("READ_MEDIA_" in x or "MANAGE_EXTERNAL_STORAGE" in x for x in perms(apk))
        # Guard against accidental bloat (e.g. a debug/unshrunk build). Raised
        # from 35 MB when the report-opening sound cues were added (round 13).
        assert 0 < Path(apk).stat().st_size < 38_000_000
print(f"{abi}: signature, manifest contract and native libraries verified; {Path(apk).stat().st_size} bytes")
PY
install -m 600 "$apk" "$artifact"
sha256sum "$artifact"
