#!/usr/bin/env bash
# Red team on a real Android (emulator, security round 06-12): the attacker
# holds the phone. Offline only — the network is cut first, and the build
# points at an unreachable server, so nothing real is ever touched.
#   1. install the obfuscated release; cut the network (offline-first use)
#   2. debugger / private-data access: run-as must be refused
#   3. hostile deep links and intents: no crash
#   4. crash storm: thousands of random taps, swipes, rotations (monkey)
#   5. the process must survive; any native crash / ANR fails the run
set -uo pipefail
apk="$1"; out="$2"; : > "$out"
log() { echo "$*" | tee -a "$out"; }
fail=0
aapt2=$(ls "$ANDROID_HOME"/build-tools/*/aapt2 | tail -1)
pkg=$("$aapt2" dump badging "$apk" | sed -n "s/^package: name='\([^']*\)'.*/\1/p")
log "package: $pkg"
adb install -r "$apk" >/dev/null || { log "FAIL install"; exit 1; }
adb shell svc wifi disable; adb shell svc data disable
adb shell cmd connectivity airplane-mode enable 2>/dev/null || true
adb logcat -c
adb shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
sleep 20
adb shell pidof "$pkg" >/dev/null && log "OK starts offline" || { log "FAIL app died on offline start"; fail=1; }

# What Android itself recorded for the installed app (independent of the
# emulator image, which is a userdebug build where run-as is always allowed).
flags=$(adb shell dumpsys package "$pkg" | grep -m1 -E "^\s+flags=\[" | tr -d '\r')
log "package flags:$flags"
if echo "$flags" | grep -q "DEBUGGABLE"; then
  log "FAIL the installed app is debuggable (debugger / run-as reach its data)"; fail=1
else
  log "OK not debuggable"
fi
if echo "$flags" | grep -q "ALLOW_BACKUP"; then
  log "FAIL adb backup allowed (the local ledger could be copied off the phone)"; fail=1
else
  log "OK backup of app data refused"
fi
debug_build=$(adb shell getprop ro.debuggable | tr -d '\r')
runas=$(adb shell run-as "$pkg" ls files 2>&1 | tr -d '\r' | head -2 | tr '\n' ' ')
if [ "$debug_build" != "1" ] && ! echo "$runas" | grep -qiE "not debuggable|unknown package|is unknown"; then
  log "FAIL run-as reached the app's private data on a user build: $runas"; fail=1
else
  log "info: run-as on this image (ro.debuggable=$debug_build): $runas"
fi

for uri in "fyona://open/%00%00" "fyona://../../../../etc/passwd" "https://erp.fyonacompany.com/pay?x=%ff%fe" \
           "fyona://personal/merchants?link='%20OR%201=1--" "content://$pkg.provider/../../databases"; do
  adb shell am start -a android.intent.action.VIEW -d "\"$uri\"" "$pkg" >/dev/null 2>&1
  sleep 2
done
adb shell pidof "$pkg" >/dev/null && log "OK hostile deep links handled" || { log "FAIL hostile deep link killed the app"; fail=1; }
adb shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 5

adb shell monkey -p "$pkg" --pct-syskeys 0 --pct-appswitch 5 --pct-rotation 5 \
  --throttle 40 -s 6193 -v 3000 > monkey.txt 2>&1
if grep -qE "// CRASH|// NOT RESPONDING|Monkey aborted" monkey.txt; then
  log "FAIL crash storm: $(grep -m3 -E '// CRASH|NOT RESPONDING|aborted' monkey.txt | tr '\n' ' ')"; fail=1
else
  log "OK crash storm: 3000 random events, no crash, no ANR"
fi
adb logcat -d > logcat.txt
if grep -E "FATAL EXCEPTION|Fatal signal" logcat.txt | grep -q .; then
  log "FAIL native crash: $(grep -m2 -E 'FATAL EXCEPTION|Fatal signal' logcat.txt | tr '\n' ' ')"; fail=1
fi
unhandled=$(grep -c "Unhandled Exception" logcat.txt || true)
log "info: Dart unhandled exceptions during the storm: $unhandled"
grep -m5 -A2 "Unhandled Exception" logcat.txt | sed 's/^/  /' >> "$out" || true
exit $fail
