# FYONA ERP — Store compliance & platform readiness (2026-12-05)

Status of the cross-platform production-readiness work. Facts only; every
"done" item has a test or a build check behind it. Real-device checks are in
the separate acceptance gate at the end and are **not** counted as passed.

## 1. Google Play — photo/video permissions (version 2019 violation)

Root cause: `open_filex` 4.7.0 merges `READ_MEDIA_IMAGES/VIDEO/AUDIO` (and the
legacy storage grants) into the app manifest.

Fix (`android/app/src/main/AndroidManifest.xml`):
- `tools:node="remove"`: READ_MEDIA_IMAGES, READ_MEDIA_VIDEO, READ_MEDIA_AUDIO,
  READ_MEDIA_VISUAL_USER_SELECTED, MANAGE_EXTERNAL_STORAGE.
- READ_EXTERNAL_STORAGE capped at `maxSdkVersion=32`, WRITE_EXTERNAL_STORAGE at `28`.
- Features kept: images/videos come from the Android Photo Picker
  (`useAndroidPhotoPicker = true`), saving goes through MediaStore (Q+) and
  the legacy path below Q, and files are opened only from app directories
  (no permission needed).
- CI gate: `tools/ci/check_android_permissions.sh` fails the Android job if
  any broad media/storage permission comes back (APK or AAB).
- Verified on the release bundle (aapt2 xmltree of the AAB manifest):
  versionCode 6195, targetSdk 36, no READ_MEDIA_* and no MANAGE_EXTERNAL_STORAGE.
- `tools/claude/build_play_aab.sh <build> <out>` builds the Play bundle with the
  same release defines as the tested APKs and signs it ONLY with the upload
  key (fingerprint checked: `2B:8F:…:B2:88`).

## 2. Library × platform matrix (from each library's own pubspec)

| Library | version | android | ios | windows | macos | web |
|---|---|---|---|---|---|---|
| archive | 4.0.9 | ✓ | ✓ | ✓ | ✓ | ✓ |
| async | 2.13.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| audioplayers | 6.8.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| cached_network_image | 3.4.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| collection | 1.19.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| connectivity_plus | 6.1.5 | ✓ | ✓ | ✓ | ✓ | ✓ |
| country_picker | 2.0.28 | ✓ | ✓ | ✓ | ✓ | ✓ |
| crypto | 3.0.7 | ✓ | ✓ | ✓ | ✓ | ✓ |
| cryptography | 2.9.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| csv | 8.0.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| cupertino_icons | 1.0.9 | ✓ | ✓ | ✓ | ✓ | ✓ |
| device_info_plus | 11.5.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| dio | 5.10.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| equatable | 2.1.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| ffi | 2.2.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| file_picker | 11.0.2 | ✓ | ✓ | ✓ | ✓ | ✓ |
| firebase_auth | 5.7.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| firebase_core | 3.15.2 | ✓ | ✓ | ✓ | ✓ | ✓ |
| firebase_messaging | 15.2.10 | ✓ | ✓ | — | ✓ | ✓ |
| fl_chart | 1.2.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| flutter_local_notifications | 22.1.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| flutter_riverpod | 2.6.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| flutter_screenutil | 5.9.3 | ✓ | ✓ | ✓ | ✓ | ✓ |
| flutter_secure_storage | 10.3.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| flutter_stripe | 13.1.0 | ✓ | ✓ | — | — | ✓ |
| gal | 2.3.3 | ✓ | ✓ | ✓ | ✓ | — |
| go_router | 17.3.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| google_sign_in | 6.3.0 | ✓ | ✓ | — | ✓ | ✓ |
| hugeicons | 1.1.7 | ✓ | ✓ | ✓ | ✓ | ✓ |
| image | 4.9.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| image_picker | 1.2.3 | ✓ | ✓ | ✓ | ✓ | ✓ |
| image_picker_android | 0.8.13+19 | ✓ | — | — | — | — |
| image_picker_platform_interface | 2.11.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| in_app_purchase_platform_interface | 1.4.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| in_app_purchase_storekit | 0.4.17 | — | ✓ | — | ✓ | — |
| intl | 0.20.3 | ✓ | ✓ | ✓ | ✓ | ✓ |
| json_annotation | 4.12.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| local_auth | 2.3.0 | ✓ | ✓ | ✓ | ✓ | — |
| logger | 2.7.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| lottie | 3.5.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| mobile_scanner | 7.4.2 | ✓ | ✓ | — | ✓ | ✓ |
| multicast_dns | 0.3.3+1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| open_filex | 4.7.0 | ✓ | ✓ | — | — | — |
| package_info_plus | 9.0.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| path | 1.9.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| path_provider | 2.1.6 | ✓ | ✓ | ✓ | ✓ | — |
| pdf | 3.13.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| permission_handler | 11.4.0 | ✓ | ✓ | ✓ | — | ✓ |
| printing | 5.15.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| qr_flutter | 4.1.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| record | 7.1.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| riverpod_annotation | 2.6.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| screenshot | 3.0.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| share_plus | 10.1.4 | ✓ | ✓ | ✓ | ✓ | ✓ |
| shared_preferences | 2.5.5 | ✓ | ✓ | ✓ | ✓ | ✓ |
| shimmer | 3.0.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| sqflite | 2.4.3 | ✓ | ✓ | — | ✓ | — |
| sqflite_common_ffi | 2.4.2+1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| synchronized | 3.4.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| timezone | 0.11.1 | ✓ | ✓ | ✓ | ✓ | ✓ |
| url_launcher | 6.3.2 | ✓ | ✓ | ✓ | ✓ | ✓ |
| uuid | 4.5.3 | ✓ | ✓ | ✓ | ✓ | ✓ |
| video_player | 2.12.0 | ✓ | ✓ | — | ✓ | ✓ |
| win32 | 5.15.0 | ✓ | ✓ | ✓ | ✓ | ✓ |
| workmanager | 0.10.10 | ✓ | ✓ | — | ✓ | ✓ |
| xml | 7.0.1 | ✓ | ✓ | ✓ | ✓ | ✓ |

**No ios implementation:** image_picker_android

**No windows implementation:** firebase_messaging, flutter_stripe, google_sign_in, image_picker_android, in_app_purchase_storekit, mobile_scanner, open_filex, sqflite, video_player, workmanager

`image_picker_android` is the Android implementation only; it is used behind
`if (platform is ImagePickerAndroid)`. Windows gaps are tracked for the
Windows phase (desktop layout + installer); nothing in this change touches
Windows behaviour.

## 3. Permissions per platform

| Platform | Removed | Added | Notes |
|---|---|---|---|
| Android | READ_MEDIA_IMAGES/VIDEO/AUDIO, READ_MEDIA_VISUAL_USER_SELECTED, MANAGE_EXTERNAL_STORAGE; legacy storage capped (≤32 / ≤28) | — | Photo Picker + MediaStore |
| iOS | — | NSCameraUsageDescription, NSPhotoLibraryUsageDescription, NSPhotoLibraryAddUsageDescription, NSFaceIDUsageDescription (ar/en `InfoPlist.strings`), push entitlement + `remote-notification` background mode | `PrivacyInfo.xcprivacy`, `ITSAppUsesNonExemptEncryption=false` |
| Windows | — | — | unchanged |

## 4. Apple App Store review — risks and status

| Guideline | Risk | Where | Status / fix | Proof |
|---|---|---|---|---|
| 5.1.1(v) account deletion | No in-app deletion | Profile | **Fixed**: Profile → Delete account (password + device-signed proof; server revokes Sign in with Apple) | `test/auth2/device_identity_test.dart` |
| 5.1.1(i) privacy policy | No policy link | Profile, payment page | **Fixed**: `/api/v1/legal/privacy` (ar/en) served by the API; links in Profile and next to the Apple button | page in `backend/app/static/legal/privacy.html` |
| 5.1.2(i) third-party AI | Sara sent data to DeepSeek without consent | all AI calls | **Fixed**: one network-layer gate — nothing reaches `/ai/*`, `/business-sara/*`, `/inventory/falcon/analyze`, `/inventory/falcon/chat` before explicit consent; withdraw in Profile | `test/privacy/ai_consent_test.dart` |
| 1.2 user-generated content | Chat without report/block | chat | **Fixed**: report (reasons + reported text to admins), block/unblock (nobody can send while blocked); admin list `GET /admin/chat-reports` | `backend/tests/unit/test_chat_safety.py`, `test/chat_page_test.dart` |
| 3.1.1 digital subscriptions | Stripe / bank transfer inside the iOS app | payment page | **Fixed**: Apple In-App Purchase (StoreKit 2); on iOS Stripe (external browser only, never WebView) and bank transfer appear only in storefronts listed in `APPLE_EXTERNAL_PURCHASE_STOREFRONTS` (default `USA`), decided by StoreKit's storefront, not IP/currency | `test/subscription/apple_iap_test.dart`, `backend/tests/unit/test_apple_iap.py` |
| 3.1.2 subscription info | Terms next to the button | Apple section | **Fixed**: StoreKit price, renewal terms, Restore Purchases, Terms (Apple EULA) and Privacy links | widget test |
| 5.2.5 Apple trademarks | Apple logo on the pay button | Apple button | **Fixed (05-12, owner authorized)**: no Apple logo; black button with the text "App Store" only, neutral store icon in the method chip | `apple_store_section.dart` |
| 4.8 login services | Google sign-in offered → Sign in with Apple must also be offered | sign-in | Sign in with Apple exists | existing |
| 2.1 demo account | Reviewer needs a working login | App Store Connect | **Owner**: create a review account (no real customer data) and put it in App Review Information | — |
| 5.1.1 privacy manifest | Required-reason APIs | `ios/Runner/PrivacyInfo.xcprivacy` | **Done** (UserDefaults CA92.1, FileTimestamp C617.1, DiskSpace E174.1, SystemBootTime 35F9.1; no tracking) | file |
| Export compliance | Encryption question at upload | Info.plist | `ITSAppUsesNonExemptEncryption=false` (standard HTTPS/OS crypto only) — owner confirms | file |
| Push / Google sign-in on iOS | No `GoogleService-Info.plist`, no APNs key in Firebase | Firebase console | **Owner**: add the iOS app in Firebase, upload an APNs key, give the plist; until then iOS push and Google sign-in do not work (everything else does) | — |

## 5. Apple In-App Purchase (StoreKit 2)

- Products: `fyona.personal.yearly` → personal, `fyona.business.yearly` → business,
  `fyona.super.yearly` → premium (Super). Must be in ONE subscription group.
- App: `appAccountToken` = FYONA user id; listener attached at launch (renewals,
  Ask to Buy, unfinished purchases); a transaction is finished only after the
  server's final answer (network errors keep it for StoreKit to re-deliver).
- Server: `POST /payments/apple/transactions`, `POST /payments/apple/notifications`
  (App Store Server Notifications V2), `GET /payments/apple/config|status`.
  JWS chain pinned to Apple Root CA G3 (SHA-256 63:34:…:91:79), bundle/app id/env
  checked, one Apple purchase bound to one FYONA account, idempotent per
  transaction and per notification, Apple's own dates (never extended twice),
  refund/revoke cancels only the period it paid for, Premium never stacks.
- Switch: `APPLE_IAP_ENABLED` (server). Off → store builds show no Apple button;
  dev builds (`FYONA_PAYMENTS_PREVIEW=true`) show it disabled.
- In-App Purchase key 95XSXULG4J: on the server only (mode 600), never in the
  repo or app; Apple accepted it (sandbox API answered "no notification URL set").
- Revenue booking for Apple sales is NOT added (no new accounting); invoices are
  created (`payment_method="apple"`, amount = Apple customer price).

## 6. TestFlight pipeline

`.github/workflows/ios-testflight.yml` — manual only, internal TestFlight only
(`testFlightInternalTestingOnly`), never submits for review. Keys only from
GitHub Secrets `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`; the key file lives
in `$RUNNER_TEMP` for the run and is deleted. Automatic signing through the API
key (team G8M372GCZX, bundle `com.fyona.erp.fyonaFlutter`). Checks the archive
for the privacy manifest, usage strings and bundle id before upload.
`ASC_KEY_ID` and `ASC_ISSUER_ID` are set; **`ASC_KEY_P8` (key 32M54J55VH) is
missing** — not found on this server, the production server or GitHub.

## 7. Acceptance gate — real devices (NOT counted as passed)

- iPhone/iPad: Sandbox purchase of each plan, Restore on a second device,
  refund via Apple → access ends, Ask to Buy, Face ID, camera/photos prompts in
  Arabic, push (after Firebase iOS setup), Sign in with Apple.
- Android: photo/video pick and save on Android 9, 12, 13, 14, 15; Play
  pre-launch report clean of the media-permission warning.
- Windows: printers, DPI 100–200 %, multi-monitor (Windows phase).
