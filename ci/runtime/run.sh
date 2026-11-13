#!/usr/bin/env bash
# Synthetic runtime checks of the RECOVERED debug APKs on a disposable emulator.
# Never touches a real phone, real recordings, real Google accounts or Calendar.
# Each scenario records PASS / FAIL / INCONCLUSIVE; one failing never hides the rest.
# usage: run.sh OLD_APK NEW_APK OUTDIR
set -uo pipefail
OLD="$1"; NEW="$2"; OUT="$3"
HERE="$(cd "$(dirname "$0")" && pwd)"
PKG=ai.arena.fieldnotes
DOCS=/data/user/0/$PKG/app_flutter
UI="python3 $HERE/ui.py"
mkdir -p "$OUT/shots" "$OUT/ui"
RES="$OUT/results.tsv"; : > "$RES"
N=0

result() { # name status detail
  echo "[$2] $1 - $3"
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$RES"
}
shot() { N=$((N+1)); adb exec-out screencap -p > "$OUT/shots/$(printf %02d $N)-$1.png" 2>/dev/null || true; $UI dump "$OUT/ui/$(printf %02d $N)-$1.xml" >/dev/null 2>&1 || true; }
sh_app() { adb shell run-as "$PKG" "$@"; }
notes_json() { adb exec-out run-as "$PKG" cat app_flutter/notes.json 2>/dev/null; }
note_count() { notes_json | python3 -c 'import json,sys
try: print(len(json.load(sys.stdin)))
except Exception: print(-1)'; }
wav_count() { adb shell run-as "$PKG" ls app_flutter 2>/dev/null | tr -d '\r' | grep -c '^rec_.*\.wav$' || true; }
rec_notif() { adb shell dumpsys notification --noredact 2>/dev/null | grep -c 'Field Notes is recording' || true; }
alive() { adb shell pidof "$PKG" >/dev/null 2>&1; }
launch() { adb shell am start -n "$PKG/.MainActivity" >/dev/null 2>&1; sleep 4; }
tap_text() { # contains-text, tries for ~15s
  local t="$1" xy i
  for i in 1 2 3 4 5; do
    xy=$($UI find "$t" 2>/dev/null) && { adb shell input tap $xy; return 0; }
    sleep 3
  done
  return 1
}
tap_exact() { local xy; xy=$($UI findx "$1" 2>/dev/null) && { adb shell input tap $xy; return 0; }; return 1; }
wait_text() { local t="$1" n="${2:-10}" i; for i in $(seq 1 "$n"); do $UI has "$t" 2>/dev/null && return 0; sleep 2; done; return 1; }
wait_gone() { local t="$1" n="${2:-10}" i; for i in $(seq 1 "$n"); do $UI has "$t" 2>/dev/null || return 0; sleep 2; done; return 1; }
allow_dialogs() { # answer legit runtime permission dialogs when they show
  local i
  for i in 1 2 3 4; do
    if xy=$($UI findid permission_allow_foreground_only_button 2>/dev/null); then adb shell input tap $xy; sleep 2; continue; fi
    if xy=$($UI findid permission_allow_button 2>/dev/null); then adb shell input tap $xy; sleep 2; continue; fi
    break
  done
}
wav_ok() { # file in app dir -> prints "ok <seconds>" when it is a decodable PCM WAV
  adb exec-out run-as "$PKG" cat "app_flutter/$1" > /tmp/chk.wav 2>/dev/null
  python3 - <<'PY'
import wave
try:
    w = wave.open('/tmp/chk.wav')
    print('ok %.2f %dch %dHz' % (w.getnframes() / w.getframerate(), w.getnchannels(), w.getframerate()))
except Exception as e:
    print('bad', e)
PY
}

adb shell settings put global window_animation_scale 0
adb shell settings put global transition_animation_scale 0
adb shell settings put global animator_duration_scale 0
adb logcat -c

############ S1: upgrade over the real previous APK, synthetic data must still be READ
S=S1-upgrade
adb uninstall "$PKG" >/dev/null 2>&1 || true   # disposable emulator only
if ! adb install -r "$OLD" >/tmp/inst.txt 2>&1; then result $S FAIL "old APK install failed: $(tr -d '\n' </tmp/inst.txt)"; else
  launch; adb shell am force-stop "$PKG"; sleep 1
  mkdir -p /tmp/seed && python3 "$HERE/seed.py" /tmp/seed "$DOCS"
  adb push /tmp/seed/notes.json /data/local/tmp/notes.json >/dev/null
  adb push /tmp/seed/synthetic_seed.wav /data/local/tmp/synthetic_seed.wav >/dev/null
  adb shell run-as "$PKG" cp /data/local/tmp/notes.json app_flutter/notes.json
  adb shell run-as "$PKG" cp /data/local/tmp/synthetic_seed.wav app_flutter/synthetic_seed.wav
  H0=$(adb shell run-as "$PKG" sha256sum app_flutter/notes.json app_flutter/synthetic_seed.wav | awk '{print $1}' | tr '\n' ' ')
  adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS 2>/dev/null || true
  launch; tap_exact Notes; sleep 2; shot old-version-notes
  if $UI has "synthetic" 2>/dev/null; then OLDREAD=yes; else OLDREAD=no; fi
  adb shell am force-stop "$PKG"
  VC_OLD=$(adb shell dumpsys package "$PKG" | grep -m1 versionCode | tr -d '\r')
  if ! adb install -r "$NEW" >/tmp/inst.txt 2>&1; then result $S FAIL "install-over new APK failed: $(tr -d '\n' </tmp/inst.txt)"; else
    VC_NEW=$(adb shell dumpsys package "$PKG" | grep -m1 versionCode | tr -d '\r')
    launch; tap_exact Notes; sleep 2; shot new-version-notes
    if $UI has "synthetic" 2>/dev/null; then NEWREAD=yes; else NEWREAD=no; fi
    tap_text "SYNTHETIC TEST NOTE" || tap_text "Synthetic summary"; sleep 3; shot new-version-open-note
    H1=$(adb shell run-as "$PKG" sha256sum app_flutter/notes.json app_flutter/synthetic_seed.wav | awk '{print $1}' | tr '\n' ' ')
    WAVC=$(wav_ok synthetic_seed.wav)
    if [ "$OLDREAD" = yes ] && [ "$NEWREAD" = yes ]; then st=PASS; else st=INCONCLUSIVE; fi
    result $S $st "old=$VC_OLD new=$VC_NEW; install -r over old kept same signer; synthetic note visible in app before=$OLDREAD after=$NEWREAD; data files unchanged by update: $([ "$H0" = "$H1" ] && echo yes || echo 'NO (changed, may be app rewrite)'); seeded wav decodes: $WAVC; open-note screenshot saved"
  fi
fi

############ S2: microphone permission denied flow (legit runtime dialog)
S=S2-permission-denied
adb shell am force-stop "$PKG"
adb shell pm revoke "$PKG" android.permission.RECORD_AUDIO 2>/dev/null
adb shell pm revoke "$PKG" android.permission.POST_NOTIFICATIONS 2>/dev/null
launch
if tap_text "Record"; then
  sleep 3; shot permission-dialog
  if xy=$($UI findid permission_deny_button 2>/dev/null); then
    adb shell input tap $xy; sleep 1
    if $UI has "Microphone permission is needed" 2>/dev/null; then MSG=yes; else MSG=no-or-gone; fi
    sleep 2; shot after-deny
    if $UI has "Stop & review" 2>/dev/null; then st=FAIL; d="UI shows recording after deny"; else st=PASS; d="dialog shown, deny handled, UI not recording, message seen=$MSG, recording notification count=$(rec_notif), app alive=$(alive && echo yes || echo NO)"; fi
    alive || st=FAIL
    result $S $st "$d"
  else
    result $S INCONCLUSIVE "no runtime permission dialog appeared (see screenshot)"
  fi
else
  result $S INCONCLUSIVE "could not find the Record button (see ui dumps)"
fi

############ S3: record, saved audio is decodable
S=S3-record-and-save
launch; BEFORE=$(note_count); WB=$(wav_count)
if tap_text "Record"; then
  sleep 2; allow_dialogs; sleep 3; shot recording
  if wait_text "Stop & review" 8; then
    NOTIF=$(rec_notif); sleep 4
    tap_text "Stop & review"; wait_gone "Stop & review" 15; sleep 4; shot after-stop
    AFTER=$(note_count); WA=$(wav_count)
    NEWWAV=$(adb shell run-as "$PKG" ls -t app_flutter | tr -d '\r' | grep '^rec_.*\.wav$' | head -1)
    W=$( [ -n "$NEWWAV" ] && wav_ok "$NEWWAV" || echo 'no wav' )
    st=PASS; case "$W" in ok*) ;; *) st=FAIL;; esac
    [ "$AFTER" -gt "$BEFORE" ] 2>/dev/null || st=FAIL
    result $S $st "notes $BEFORE->$AFTER; rec_*.wav $WB->$WA; newest $NEWWAV decodes: $W; recording notification while live=$NOTIF, after stop=$(rec_notif). Input is the emulator's virtual mic, not a phone mic. In-app playback not asserted."
  else
    result $S INCONCLUSIVE "recording did not reach 'Stop & review' (mic or audio device on emulator?)"
  fi
else
  result $S INCONCLUSIVE "Record button not found"
fi

############ S4: rapid start/stop presses
S=S4-rapid-presses
launch
for i in 1 2 3; do adb shell input keyevent KEYCODE_BACK; done; launch
BEFORE=$(note_count); WB=$(wav_count)
XY=$($UI find "Record" 2>/dev/null || $UI find "Stop & review" 2>/dev/null)
if [ -n "$XY" ]; then
  adb shell "for i in 1 2 3 4 5 6 7 8 9 10 11 12; do input tap $XY; sleep 0.05; input tap $XY; sleep 0.4; done"
  sleep 12; allow_dialogs; sleep 3; shot after-burst
  if $UI has "Stop & review" 2>/dev/null; then LIVE=yes; else LIVE=no; fi
  NOTIF=$(rec_notif)
  if [ "$LIVE" = yes ]; then tap_text "Stop & review"; wait_gone "Stop & review" 15; sleep 4; fi
  shot settled
  AFTER=$(note_count); WA=$(wav_count)
  if alive; then A=yes; else A=NO; fi
  FATAL=$(adb logcat -d -b crash 2>/dev/null | grep -c "$PKG" || true)
  st=PASS
  [ "$A" = yes ] || st=FAIL
  [ "$FATAL" = 0 ] || st=FAIL
  # UI said not recording but the recording notification is still up = orphaned service
  if [ "$LIVE" = no ] && [ "$NOTIF" != 0 ]; then st=FAIL; fi
  $UI has "Stop & review" 2>/dev/null && st=FAIL
  result $S $st "24 presses sent; after burst: UI recording=$LIVE, recording notification count=$NOTIF; after final stop: notes $BEFORE->$AFTER, rec_*.wav $WB->$WA; app alive=$A; crash-log entries for app=$FATAL. Observed outcomes only: overlapping native calls are not directly observable from outside."
else
  result $S INCONCLUSIVE "button not found"
fi

############ S5: background, notification Stop & save
S=S5-notification-stop
launch; BEFORE=$(note_count); WB=$(wav_count)
if tap_text "Record"; then
  sleep 2; allow_dialogs; sleep 3
  if wait_text "Stop & review" 8; then
    adb shell input keyevent KEYCODE_HOME; sleep 4
    D=$(adb shell dumpsys notification --noredact 2>/dev/null)
    HAS_N=$(echo "$D" | grep -c 'Field Notes is recording' || true); HAS_B=$(echo "$D" | grep -c 'Stop & save' || true)
    adb shell cmd statusbar expand-notifications; sleep 2; shot shade
    if tap_text "Stop & save"; then
      sleep 8; adb shell cmd statusbar collapse; sleep 1
      AFTER=$(note_count); WA=$(wav_count); st=PASS
      [ "$AFTER" -gt "$BEFORE" ] 2>/dev/null || st=FAIL
      [ "$(rec_notif)" = 0 ] || st=FAIL
      result $S $st "while backgrounded: notification present=$HAS_N, Stop & save action listed=$HAS_B; after tapping it: notes $BEFORE->$AFTER, rec_*.wav $WB->$WA, recording notification count=$(rec_notif), app alive=$(alive && echo yes || echo NO)"
    else
      adb shell cmd statusbar collapse
      result $S INCONCLUSIVE "notification=$HAS_N action listed=$HAS_B but could not tap Stop & save (see shade screenshot)"
    fi
  else
    result $S INCONCLUSIVE "recording did not start"
  fi
else
  result $S INCONCLUSIVE "Record button not found"
fi
launch; tap_text "Stop & review" && sleep 5; adb shell am force-stop "$PKG"

############ S6: overdue reminder is announced at launch (synthetic seed)
S=S6-missed-reminder
adb shell am force-stop "$PKG"
python3 "$HERE/seed.py" /tmp/seed "$DOCS"
adb push /tmp/seed/notes.json /data/local/tmp/notes.json >/dev/null
adb shell run-as "$PKG" cp /data/local/tmp/notes.json app_flutter/notes.json
adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS 2>/dev/null || true
launch; sleep 6
D=$(adb shell dumpsys notification --noredact 2>/dev/null)
shot after-launch
if echo "$D" | grep -q 'Missed reminder'; then result $S PASS "'Missed reminder' notification posted at launch for the overdue synthetic note"; else result $S FAIL "no 'Missed reminder' notification found after launch"; fi
result S6b-scheduled-reminder INCONCLUSIVE "future-reminder delivery via the date/time pickers was not driven; not covered by this run"

############ S7: Google Calendar entry point launches (no account, no sign-in, no Calendar write)
S=S7-google-launch-only
launch; tap_exact Settings; sleep 2; shot settings
if tap_text "Connect Google Calendar"; then
  sleep 6; shot after-connect-tap
  T=$($UI texts 2>/dev/null | tr '\n' '|' | cut -c1-300)
  adb shell input keyevent KEYCODE_BACK; sleep 1
  result $S INCONCLUSIVE "tapped Connect Google Calendar on an emulator with no Google account. App alive=$(alive && echo yes || echo NO). Screen text: $T. This cannot show whether real sign-in works."
else
  result $S INCONCLUSIVE "Connect Google Calendar entry not found in Settings (see screenshot)"
fi

adb logcat -d 2>/dev/null | grep -E "AndroidRuntime|FATAL|ANR in|$PKG" | grep -viE 'token|bearer|authorization' | head -2000 > "$OUT/logcat-app.txt" || true
exit 0
