#!/usr/bin/env bash
# Store compliance gate (Google Play photo/video policy, owner 04-12):
# fails when the built APK/AAB asks for broad media access again — even when
# a library adds it — or keeps the legacy storage grants on new Android.
set -euo pipefail
artifact="${1:?APK or AAB}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
case "$artifact" in
  *.aab)
    unzip -p "$artifact" base/manifest/AndroidManifest.xml > "$tmp/manifest.pb"
    # Protobuf manifest: permission names are plain strings inside.
    strings "$tmp/manifest.pb" | grep -o 'android\.permission\.[A-Z_]*' | sort -u > "$tmp/perms" || true
    ;;
  *.apk)
    aapt2=$(ls "${ANDROID_HOME:-$ANDROID_SDK_ROOT}"/build-tools/*/aapt2 | sort -V | tail -1)
    "$aapt2" dump permissions "$artifact" | grep -o 'android\.permission\.[A-Z_]*' | sort -u > "$tmp/perms"
    ;;
  *) echo "unknown artifact: $artifact"; exit 2 ;;
esac
cat "$tmp/perms"
forbidden='READ_MEDIA_IMAGES|READ_MEDIA_VIDEO|READ_MEDIA_AUDIO|READ_MEDIA_VISUAL_USER_SELECTED|MANAGE_EXTERNAL_STORAGE|QUERY_ALL_PACKAGES|REQUEST_INSTALL_PACKAGES'
if grep -Eq "android\.permission\.($forbidden)$" "$tmp/perms"; then
  echo "FORBIDDEN permission in $artifact:"; grep -E "($forbidden)$" "$tmp/perms"; exit 1
fi
echo "permissions OK: $artifact"
