#!/bin/bash
# Временный сервер Nextcloud на http://127.0.0.1:8088 для проверки экранов
set -euo pipefail
# Самую новую версию PHP сервер может ещё не поддерживать
brew install -q php@8.4 >/dev/null 2>&1
export PATH="$(brew --prefix php@8.4)/bin:$PATH"
cd "${RUNNER_TEMP:-/tmp}"
curl -fsSL https://download.nextcloud.com/server/releases/latest.tar.bz2 | tar xj
cd nextcloud
occ() { php -d memory_limit=1G occ "$@"; }
occ maintenance:install --database sqlite --admin-user admin --admin-pass "Admin-pass-9812"
occ config:system:set trusted_domains 0 --value 127.0.0.1 >/dev/null
OC_PASS=Test-pass-9812 occ user:add --password-from-env --display-name "Дмитрий" tester
occ user:setting tester files quota "20 GB"
(PHP_CLI_SERVER_WORKERS=8 nohup php -d memory_limit=1G -S 127.0.0.1:8088 >/tmp/php.log 2>&1 &)
for _ in $(seq 20); do curl -fs http://127.0.0.1:8088/status.php && break; sleep 1; done
dav() { curl -fsS -u tester:Test-pass-9812 "$@" >/dev/null; }
root=http://127.0.0.1:8088/remote.php/dav/files/tester
for name in Документы Дизайн Музыка Работа Рецепты; do
  dav -X MKCOL "$root/$(php -r 'echo rawurlencode($argv[1]);' "$name")"
done
work=$(php -r 'echo rawurlencode("Работа");')
for n in 1 2 3; do printf 'Отчёт %s\n' "$n" | dav -T - "$root/$work/report-$n.txt"; done
# Снимок с местом съёмки для карты; место сервер читает в фоновой задаче
dav -T tools/dublin.jpg "$root/Photos/dublin.jpg" 2>/dev/null || dav -T "$GITHUB_WORKSPACE/tools/dublin.jpg" "$root/Photos/dublin.jpg"
# Снимки с местами по всему миру и с испорченными координатами
dav -X MKCOL "$root/Geo"
(cd "${GITHUB_WORKSPACE:-.}/tools/geo" && for f in *.jpg; do dav -T "$f" "$root/Geo/$f"; done)
for _ in 1 2; do php -d memory_limit=1G cron.php || true; done
dav -T "${GITHUB_WORKSPACE:-.}/tools/film.mkv" "$root/$work/film.mkv"
dav -T "${GITHUB_WORKSPACE:-.}/tools/clip.mp4" "$root/$work/clip.mp4"
printf "1\n00:00:00,000 --> 00:01:00,000\nСубтитры рядом с фильмом\n" | dav -T - "$root/$work/film.srt"
dav -T "${GITHUB_WORKSPACE:-.}/tools/song.mp3" "$root/$(php -r 'echo rawurlencode("Музыка");')/song.mp3"
dav -T "${GITHUB_WORKSPACE:-.}/tools/dark.mp4" "$root/Photos/dark.mp4"
arc=$(php -r 'echo rawurlencode("Архивы");'); dav -X MKCOL "$root/$arc"
for f in five.rar old.rar seven.7z windows.zip locked.zip; do dav -T "${GITHUB_WORKSPACE:-.}/Packages/CloudCore/Tests/CloudArchiveTests/Samples/$f" "$root/$arc/$f"; done
# Большой файл: уходит частями
head -c 47000000 /dev/urandom > /tmp/zapis.bin; dav -T /tmp/zapis.bin "$root/$work/zapis.bin"
