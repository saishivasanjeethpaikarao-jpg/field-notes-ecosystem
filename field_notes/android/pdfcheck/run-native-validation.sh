#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
./gradlew :pdfcheck:assembleDebug :pdfcheck:assembleDebugAndroidTest
APP=../build/pdfcheck/outputs/apk/debug/pdfcheck-debug.apk
TEST=../build/pdfcheck/outputs/apk/androidTest/debug/pdfcheck-debug-androidTest.apk
test -s "$APP" && test -s "$TEST"
adb install -r -t "$APP"
adb install -r -t "$TEST"
mkdir -p ../../native-validation
adb shell am instrument -w -r ai.arena.fieldnotes.pdfcheck.test/androidx.test.runner.AndroidJUnitRunner | tee ../../native-validation/instrumentation.txt
grep -q 'OK (4 tests)' ../../native-validation/instrumentation.txt
if grep -E 'FAILURES!!!|INSTRUMENTATION_FAILED|Process crashed' ../../native-validation/instrumentation.txt; then exit 1; fi
for name in native-photo.png native-photo.pdf native-mixed.png; do
  adb exec-out run-as ai.arena.fieldnotes.pdfcheck cat "files/$name" > "../../native-validation/$name"
done
python3 - <<'PY'
from pathlib import Path
p=Path('../../native-validation')
for n in ['native-photo.png','native-mixed.png']:
    b=(p/n).read_bytes()
    assert b.startswith(b'\x89PNG\r\n\x1a\n') and len(b)>1000, 'Missing actual PNG: '+n
assert (p/'native-photo.pdf').read_bytes().startswith(b'%PDF-'), 'Missing actual PDF'
PY
