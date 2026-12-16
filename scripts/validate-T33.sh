#!/bin/zsh
# T33 validator: «Підключитися до сервера» — addresses, saved servers, the menu (selftest), and REAL mounts of throwaway
# local servers: WebDAV (Apache from macOS) and FTP (rclone serve ftp), both on 127.0.0.1 with a test login. Each is mounted,
# read, unmounted; the FTP one also by an address without a scheme (Rustlift finds out it is FTP). Run after build.sh.
# Everything it starts it stops, and its folder is removed even after a crash.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
APP=${RUSTLIFT_APP:-/Applications/Rustlift.app/Contents/MacOS/Rustlift}
work=$(mktemp -d /tmp/rustlift-t33.XXXXXX)
pids=()
cleanup() {
  for p in $pids; do kill "$p" 2>/dev/null; done
  mount | grep -q " on /Volumes/127.0.0.1 " && diskutil unmount force /Volumes/127.0.0.1 >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

out=$("$APP" --selftest 2>/dev/null | grep -a "сервер:")
[[ -n "$out" ]] && ! echo "$out" | grep -q "^FAIL" && ok "selftest: адреси, список, меню, визначення сервера (${$(echo "$out" | wc -l)// /} перевірок)" || { bad "selftest T33"; echo "$out"; }

# --- WebDAV
HTTPD=/usr/sbin/httpd
MODS=/usr/libexec/apache2
if [[ ! -x $HTTPD || ! -f $MODS/mod_dav_fs.so ]]; then
  echo "SKIP WebDAV: у macOS нема Apache з WebDAV"
elif mount | grep -q " on /Volumes/127.0.0.1 "; then
  echo "SKIP WebDAV: /Volumes/127.0.0.1 уже зайнятий (відʼєднай його й повтори)"
else
  port=$((20000 + RANDOM % 10000))
  mkdir -p "$work/dav/Монтаж" "$work/dav/Фото"; echo "тест" > "$work/dav/Монтаж/сценарій.txt"
  cat > "$work/httpd.conf" <<CONF
ServerRoot "/usr"
Listen 127.0.0.1:$port
PidFile "$work/httpd.pid"
ServerName 127.0.0.1
LoadModule mpm_prefork_module libexec/apache2/mod_mpm_prefork.so
LoadModule authz_core_module libexec/apache2/mod_authz_core.so
LoadModule unixd_module libexec/apache2/mod_unixd.so
LoadModule dav_module libexec/apache2/mod_dav.so
LoadModule dav_fs_module libexec/apache2/mod_dav_fs.so
LoadModule dav_lock_module libexec/apache2/mod_dav_lock.so
DAVLockDB "$work/davlock"
ErrorLog "$work/error.log"
DocumentRoot "$work/dav"
<Directory "$work/dav">
  Dav On
  Require all granted
</Directory>
CONF
  "$HTTPD" -X -f "$work/httpd.conf" >"$work/httpd.out" 2>&1 &
  pids+=($!)
  for i in {1..20}; do curl -s -o /dev/null -X PROPFIND "http://127.0.0.1:$port/" && break; sleep 0.5; done
  live=$(timeout 120 "$APP" --server-mount-check "http://127.0.0.1:$port/" --no-ui --guest 2>&1)
  echo "$live" | grep -q "усе гаразд" && ok "WebDAV: монтується, читається, видно у списку, від'єднується" || { bad "WebDAV"; echo "$live"; }
  mount | grep -q " on /Volumes/127.0.0.1 " && bad "після WebDAV лишилась змонтована тека" || ok "після WebDAV нічого не змонтовано"
fi

# --- FTP through rclone
RCLONE=$(command -v rclone || ls /opt/homebrew/bin/rclone /usr/local/bin/rclone 2>/dev/null | head -1)
if [[ -z "$RCLONE" ]]; then
  echo "SKIP FTP: rclone не встановлено (Налаштування ▸ Додатково)"
else
  fport=$((30000 + RANDOM % 10000))
  mkdir -p "$work/ftp/Монтаж"; echo "тест" > "$work/ftp/Монтаж/сценарій.txt"; echo x > "$work/ftp/кадр.jpg"
  mkdir -p "$work/ftp/Архів"; echo x > "$work/ftp/Архів/нотатка.txt"
  # A real clip: the app must not read it by itself (one ffprobe over FTP is enough to break the connection).
  command -v ffmpeg >/dev/null && ffmpeg -v error -f lavfi -i testsrc=s=1280x720:r=25 -t 20 -c:v mjpeg -q:v 2 "$work/ftp/кліп.mov" </dev/null
  "$RCLONE" serve ftp "$work/ftp" --addr 127.0.0.1:$fport --user t --pass t --dir-cache-time 1s >"$work/ftp.out" 2>&1 &
  pids+=($!)
  for i in {1..20}; do nc -z 127.0.0.1 $fport 2>/dev/null && break; sleep 0.3; done
  live=$(RUSTLIFT_TEST_SERVER_DIR="$work/ftp" RUSTLIFT_TEST_PASSWORD=t timeout 150 "$APP" --server-mount-check "ftp://t@127.0.0.1:$fport/" 2>&1)
  echo "$live" | grep -q "усе гаразд" && ok "FTP: монтується через rclone, читається, від'єднується, rclone зупиняється" || { bad "FTP"; echo "$live"; }
  live=$(RUSTLIFT_TEST_PASSWORD=t timeout 150 "$APP" --server-mount-check "t@127.0.0.1:$fport/Монтаж" 2>&1)
  echo "$live" | grep -q "усе гаразд" && ok "FTP без схеми в адресі: Rustlift сам визначив, що це FTP" || { bad "FTP без схеми"; echo "$live"; }
  live=$(RUSTLIFT_TEST_PASSWORD=t timeout 150 "$APP" --server-mount-check "smb://t@127.0.0.1:$fport/" 2>&1)
  echo "$live" | grep -q "усе гаразд" && ok "FTP під хибним smb:// у адресі: Rustlift виправив схему за портом" || { bad "FTP під smb://"; echo "$live"; }
  # Only the check's own folders (rustlift-t33-check-*): a connection of the person's own is none of the validator's business.
  mount | grep -q "rustlift-t33-check" && bad "після FTP лишилась змонтована тека" || ok "після FTP нічого не змонтовано"
  pgrep -f "rclone nfsmount.*rustlift-t33-check" >/dev/null && bad "після FTP лишився процес rclone" || ok "після FTP не лишилось процесів rclone"
  setopt nullglob
  [[ -n "$(echo ${TMPDIR:-/tmp}/rustlift-t33-check-*(N))" ]] && bad "після перевірок лишилась тимчасова тека" || ok "тимчасових тек не лишилось"
fi

[[ $fail -eq 0 ]] && echo "T33: усе зелене" || echo "T33: є помилки"
rl_done $fail
exit $fail
