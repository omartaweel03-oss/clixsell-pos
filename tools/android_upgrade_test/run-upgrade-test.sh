#!/usr/bin/env bash
# ClixSell Android companion: install / upgrade / downgrade / signature test on an Android EMULATOR (CI only).
# Arguments: <v-old.apk> <v-new.apk> <v-new-other-key.apk> <out-dir>
#   v-old / v-new         : DEMO APKs signed with the SAME disposable TEST key, versionCode old < new
#   v-new-other-key       : the v-new APK re-signed with a DIFFERENT disposable key
# Proves with the real Android package manager:
#   clean install; in-place upgrade keeps the app's data (saved server address, AI consent) and its first-install time;
#   downgrade refused; APK signed with another key refused (and the installed app and its data are untouched);
#   the upgraded app starts; uninstall + clean install starts empty.
# The app's data is seeded with adb root (emulator google_apis image) because a release build is not debuggable.
set -uo pipefail
OLD="$1"; NEW="$2"; OTHER="$3"; OUT="$4"
PKG=com.clixsell.clixsell_pos.demo
ACT="$PKG/com.clixsell.clixsell_pos.MainActivity"
PREFS="/data/data/$PKG/shared_prefs/FlutterSharedPreferences.xml"
mkdir -p "$OUT"
REPORT="$OUT/E2E-AndroidUpgrade.txt"
pass=0; fail=0
log() { echo "$(date -u +%H:%M:%S) $*" | tee -a "$REPORT"; }
check() { if [ "$1" = "0" ]; then pass=$((pass+1)); log "PASS  $2"; else fail=$((fail+1)); log "FAIL  $2"; fi; }
vcode() { adb shell dumpsys package "$PKG" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1; }
first_install() { adb shell dumpsys package "$PKG" | sed -n 's/.*firstInstallTime=\(.*\)/\1/p' | head -1 | tr -d '\r'; }
app_running() { [ -n "$(adb shell pidof "$PKG" | tr -d '\r')" ]; }
start_app() { adb shell am start -W -n "$ACT" > /dev/null 2>&1; sleep 12; }
shot() { adb exec-out screencap -p > "$OUT/$1.png" 2>/dev/null || true; }

log "ClixSell Android upgrade test on $(adb shell getprop ro.build.version.release | tr -d '\r') (API $(adb shell getprop ro.build.version.sdk | tr -d '\r'))"
adb uninstall "$PKG" > /dev/null 2>&1 || true

# 1. clean install of the older build
r=$(adb install "$OLD" 2>&1); echo "$r" >> "$REPORT"
echo "$r" | grep -q Success; check $? "clean install of the older DEMO APK"
OLDCODE=$(vcode); log "installed versionCode $OLDCODE"
FIRST=$(first_install); log "firstInstallTime $FIRST"
start_app; app_running; check $? "older app starts and keeps running"; shot app-old

# 2. seed the app's own data exactly as the app stores it (SharedPreferences, keys prefixed with flutter.)
adb shell am force-stop "$PKG"
adb root > /dev/null 2>&1; sleep 3
UIDAPP=$(adb shell stat -c %u "/data/data/$PKG" | tr -d '\r')
adb shell "mkdir -p /data/data/$PKG/shared_prefs"
adb shell "cat > $PREFS" <<'XML'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="flutter.clixsell.mobile.serverUrl">http://10.0.2.2:8080/api</string>
    <boolean name="flutter.clixsell.mobile.aiPhotoConsent" value="true" />
</map>
XML
adb shell "chown -R $UIDAPP:$UIDAPP /data/data/$PKG/shared_prefs && restorecon -R /data/data/$PKG/shared_prefs"
adb shell "grep -q 10.0.2.2 $PREFS"; check $? "app data seeded: saved server address http://10.0.2.2:8080/api (as the app stores it)"
start_app; shot app-old-with-server

# 3. in-place upgrade with the same TEST key
adb shell am force-stop "$PKG"
r=$(adb install -r "$NEW" 2>&1); echo "$r" >> "$REPORT"
echo "$r" | grep -q Success; check $? "in-place UPGRADE with the same TEST key accepted"
NEWCODE=$(vcode); [ "$NEWCODE" -gt "$OLDCODE" ]; check $? "versionCode now $NEWCODE (was $OLDCODE)"
[ "$(first_install)" = "$FIRST" ]; check $? "same installation kept (firstInstallTime unchanged: not a reinstall)"
adb shell "grep -q 'http://10.0.2.2:8080/api' $PREFS"; check $? "saved server address preserved by the upgrade"
adb shell "grep -q 'clixsell.mobile.aiPhotoConsent' $PREFS"; check $? "AI photo consent preserved by the upgrade"
start_app; app_running; check $? "upgraded app starts and keeps running"; shot app-new

# 4. downgrade refused
r=$(adb install -r "$OLD" 2>&1); echo "$r" >> "$REPORT"
echo "$r" | grep -q INSTALL_FAILED_VERSION_DOWNGRADE; check $? "DOWNGRADE to the older versionCode refused by Android (INSTALL_FAILED_VERSION_DOWNGRADE)"
[ "$(vcode)" = "$NEWCODE" ]; check $? "still versionCode $NEWCODE after the refused downgrade"

# 5. APK signed with another key refused
r=$(adb install -r "$OTHER" 2>&1); echo "$r" >> "$REPORT"
echo "$r" | grep -q INSTALL_FAILED_UPDATE_INCOMPATIBLE; check $? "APK signed with a DIFFERENT key refused (INSTALL_FAILED_UPDATE_INCOMPATIBLE)"
adb shell "grep -q 'http://10.0.2.2:8080/api' $PREFS"; check $? "installed app and its data untouched after the refused install"

# 6. clean install after uninstall starts empty (what happens today with per-runner debug keys)
adb uninstall "$PKG" > /dev/null 2>&1
r=$(adb install "$NEW" 2>&1); echo "$r" >> "$REPORT"
echo "$r" | grep -q Success; check $? "uninstall + clean install of the newer APK"
if adb shell "test -f $PREFS && grep -q 10.0.2.2 $PREFS"; then check 1 "clean install starts without the old data"; else check 0 "clean install starts without the old data (server address must be entered again)"; fi
start_app; app_running; check $? "clean-installed app starts"; shot app-clean

if [ "$fail" -eq 0 ]; then log "RESULT: ALL PASSED ($pass checks passed)"; else log "RESULT: $fail FAILURE(S) ($pass checks passed)"; fi
[ "$fail" -eq 0 ]
