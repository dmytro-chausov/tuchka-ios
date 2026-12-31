#!/bin/bash
# Снимает экраны приложения в симуляторе iPhone
set -euo pipefail
app=$1; id=app.tuchka.ios
mkdir -p shots; fell=0
udid=$(xcrun simctl list devices available | grep "iPhone" | grep -m1 " Pro (" | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100
xcrun simctl install "$udid" "$app"
xcrun simctl privacy "$udid" grant photos "$id"
login=(-tuchkaServer http://127.0.0.1:8088 -tuchkaUser tester -tuchkaPassword Test-pass-9812 -tuchkaName Дмитрий)
shot() { # имя, пауза, аргументы
  xcrun simctl terminate "$udid" "$id" 2>/dev/null || true
  xcrun simctl launch "$udid" "$id" "${@:3}" -AppleLanguages "(ru)" -AppleLocale ru_RU >/dev/null
  sleep "$2"
  xcrun simctl io "$udid" screenshot "shots/$1.png" 2>/dev/null
  xcrun simctl spawn "$udid" launchctl list | grep -q "$id" || { echo "УПАЛО: $1"; fell=1; }
}
shot 0-login 6
shot 1-files 14 "${login[@]}"
shot 2-folder 6 "${login[@]}" -tuchkaFolder Работа
shot 3-photos 12 "${login[@]}" -tuchkaTab photos
shot 4-folders 5 "${login[@]}" -tuchkaTab folders -tuchkaSync Работа
shot 5-me 5 "${login[@]}" -tuchkaTab me
shot 6-folders-done 6 "${login[@]}" -tuchkaTab folders
xcrun simctl ui "$udid" appearance dark
shot 7-files-dark 6 "${login[@]}"
shot 8-photos-dark 6 "${login[@]}" -tuchkaTab photos -tuchkaAutoUpload YES
sleep 25; xcrun simctl io "$udid" screenshot shots/9-uploaded-dark.png 2>/dev/null
xcrun simctl spawn "$udid" launchctl list | grep -q "$id" || { echo "УПАЛО: отправка фото"; fell=1; }
echo "--- на телефоне"; find "$(xcrun simctl get_app_container "$udid" "$id" data)/Documents" -type f
echo "--- на сервере"; find "${RUNNER_TEMP:-/tmp}/nextcloud/data/tester/files" -type f | tail -25
if [ $fell = 1 ]; then
  sleep 5
  for f in $(ls -t ~/Library/Logs/DiagnosticReports/Tuchka*.ips | head -2); do python3 tools/crash.py "$f"; done
  exit 1
fi
