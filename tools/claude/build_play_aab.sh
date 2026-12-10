#!/usr/bin/env bash
# Google Play bundle: same release defines as the tested ARM64 APKs, signed
# ONLY with the Play upload key (SHA-256 2B:8F:…:B2:88). Passwords are read
# from key.properties into env vars and never echoed.
#   tools/claude/build_play_aab.sh <build-number> <out.aab>
set -euo pipefail
build="${1:?build number (above every Play upload)}"; out="${2:?output .aab}"
keydir="${FYONA_PLAY_KEY_DIR:-/root/fyona-erp/android}"
props="$keydir/key.properties"; store="$keydir/upload-keystore.jks"
expected='2B:8F:0F:B3:0A:60:80:53:FF:4D:22:EC:A0:E2:D5:60:40:80:D1:F0:2C:F5:B2:6E:A3:B8:DE:4E:55:4D:B2:88'
export ANDROID_HOME=${ANDROID_HOME:-/opt/fyona/android-sdk} JAVA_HOME=${JAVA_HOME:-/opt/fyona/java17}
export PATH=/opt/fyona/flutter/bin:$JAVA_HOME/bin:$PATH
# The server this bundle talks to (HTTPS, a fyonacompany.com host). The
# public release passes the production address; the default is the test server.
base="${FYONA_SERVER_BASE:-https://qa.fyonacompany.com:18443/api/v1}"
case "$base" in https://*.fyonacompany.com/api/v1|https://*.fyonacompany.com:*/api/v1) ;; *) echo "refused server address: $base"; exit 1;; esac
export FYONA_HTTPS_ONLY=1
# Obfuscated (security round 06-12); the symbols stay here, never in the
# bundle — upload them to Play Console only for readable crash reports.
nice -n 10 flutter build appbundle --release --no-pub --build-number="$build" \
  --obfuscate --split-debug-info="${out%.aab}-symbols" \
  --dart-define=FYONA_DIRECTORY_PILOT=true --dart-define=FYONA_DIRECTORY_PILOT_SIGNUP=true \
  --dart-define="FYONA_DIRECTORY_SETUP_URL=$base" \
  --dart-define=FYONA_BUSINESS_LEDGER_QA=true --dart-define=FYONA_BUSINESS_CASH_RELAY_QA=true \
  --dart-define=FYONA_BUSINESS_EMPLOYEE_FINANCE_QA=true \
  --dart-define=FYONA_DIRECTORY_ACCOUNT=b722efef-8a1c-4830-885b-3ad90492e837 \
  --dart-define=FYONA_DIRECTORY_ORG=0f683120-9e30-4876-ac15-6dd2decafaa6 \
  --dart-define=FYONA_DIRECTORY_BRANCH=da2e39ff-3990-4c16-863d-293fb902b93d
src=build/app/outputs/bundle/release/app-release.aab
# Drop whatever signature the build added, then sign with the upload key only.
python3 - "$src" "$out" <<'PY'
import re, sys, zipfile
src, dst = sys.argv[1:]
with zipfile.ZipFile(src) as zi, zipfile.ZipFile(dst, 'w') as zo:
    for i in zi.infolist():
        if re.match(r'META-INF/([^/]+\.(SF|RSA|DSA|EC)|MANIFEST\.MF)$', i.filename):
            continue
        zo.writestr(i, zi.read(i.filename))
PY
alias=$(grep -E '^keyAlias=' "$props" | cut -d= -f2-)
SP_ENV=$(grep -E '^storePassword=' "$props" | cut -d= -f2-) \
KP_ENV=$(grep -E '^keyPassword=' "$props" | cut -d= -f2-) \
  jarsigner -sigalg SHA256withRSA -digestalg SHA-256 -keystore "$store" \
  -storepass:env SP_ENV -keypass:env KP_ENV "$out" "$alias" >/dev/null
jarsigner -verify "$out" | grep -q 'jar verified'
got=$(keytool -printcert -jarfile "$out" | awk '/SHA256:/{print $2; exit}')
[ "$got" = "$expected" ] || { echo "WRONG signing key: $got"; exit 1; }
bash tools/ci/check_android_permissions.sh "$out" | tail -1
sha256sum "$out"
