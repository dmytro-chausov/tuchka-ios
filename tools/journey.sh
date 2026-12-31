#!/bin/bash
# Проходит приложение как человек: вход через страницу сервера, просмотр, автозагрузка в фоне
set -uo pipefail
data=$1; mkdir -p shots
udid=$(xcrun simctl list devices available | grep "iPhone" | grep -m1 " Pro (" | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
xcrun simctl boot "$udid"; xcrun simctl bootstatus "$udid" -b >/dev/null
xcodebuild test-without-building -project Tuchka.xcodeproj -scheme Journey -destination "id=$udid" -derivedDataPath "$data" \
  $(for t in ${ONLY:-}; do echo "-only-testing:TuchkaUITests/JourneyTests/$t"; done) \
  -resultBundlePath "$RUNNER_TEMP/journey.xcresult" 2>&1 | grep -E "error:|Test Case|\*\* TEST|t = .*Tap |: error:|Снимок пропущен" | tail -150
ok=${PIPESTATUS[0]}
xcrun xcresulttool export attachments --path "$RUNNER_TEMP/journey.xcresult" --output-path "$RUNNER_TEMP/att" >/dev/null
python3 - "$RUNNER_TEMP/att" <<'P'
import json, os, shutil, sys
n = 0
for test in json.load(open(sys.argv[1] + "/manifest.json")):
    for a in test["attachments"]:
        if a["exportedFileName"].endswith((".png", ".jpeg", ".heic")):
            n += 1
            name = a["suggestedHumanReadableName"]
            code = name.split("_")[0] if name[:2].isdigit() else "fail"
            shutil.copy(os.path.join(sys.argv[1], a["exportedFileName"]), "shots/%s-%d.png" % (code, n))
P
echo "--- фото на сервере"; find "$RUNNER_TEMP/nextcloud/data/tester/files/Фото с iPhone" -type f
if [ "$ok" != 0 ]; then for f in $(ls -t ~/Library/Logs/DiagnosticReports/Tuchka*.ips 2>/dev/null | head -2); do python3 tools/crash.py "$f"; done; fi
exit "$ok"
