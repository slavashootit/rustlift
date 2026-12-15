#!/bin/zsh
# T33 validator: «Підключитися до сервера» — addresses, saved servers, the menu (selftest) and a REAL mount of a
# throwaway local WebDAV server (Apache from macOS, 127.0.0.1, no password) with look-inside and unmount. Run after build.sh.
# Everything it starts it stops, and its folder is removed even after a crash.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
APP=${RUSTLIFT_APP:-/Applications/Rustlift.app/Contents/MacOS/Rustlift}

out=$("$APP" --selftest 2>/dev/null | grep -a "сервер:")
[[ -n "$out" ]] && ! echo "$out" | grep -q "^FAIL" && ok "selftest: адреси, список, меню (${$(echo "$out" | wc -l)// /} перевірок)" || { bad "selftest T33"; echo "$out"; }

HTTPD=/usr/sbin/httpd
MODS=/usr/libexec/apache2
if [[ ! -x $HTTPD || ! -f $MODS/mod_dav_fs.so ]]; then
  echo "SKIP живе підключення: у macOS нема Apache з WebDAV"
else
  work=$(mktemp -d /tmp/rustlift-t33.XXXXXX)
  pid=""
  cleanup() { [[ -n "$pid" ]] && kill "$pid" 2>/dev/null; mount | grep -q " on /Volumes/127.0.0.1 " && diskutil unmount force /Volumes/127.0.0.1 >/dev/null 2>&1; rm -rf "$work"; }
  trap cleanup EXIT
  port=$((20000 + RANDOM % 20000))
  mkdir -p "$work/root/Монтаж" "$work/root/Фото"
  echo "тест" > "$work/root/Монтаж/сценарій.txt"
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
DocumentRoot "$work/root"
<Directory "$work/root">
  Dav On
  Require all granted
</Directory>
CONF
  "$HTTPD" -X -f "$work/httpd.conf" >"$work/out.log" 2>&1 &
  pid=$!
  for i in {1..20}; do curl -s -o /dev/null -X PROPFIND "http://127.0.0.1:$port/" && break; sleep 0.5; done
  if mount | grep -q " on /Volumes/127.0.0.1 "; then
    echo "SKIP живе підключення: /Volumes/127.0.0.1 уже зайнятий (відʼєднай його й повтори)"
  else
    live=$(timeout 120 "$APP" --server-mount-check "http://127.0.0.1:$port/" --no-ui --guest 2>&1)
    echo "$live" | grep -q "усе гаразд" && ok "живе підключення: монтується, читається, видно у списку, від'єднується" || { bad "живе підключення"; echo "$live"; }
    mount | grep -q " on /Volumes/127.0.0.1 " && bad "після перевірки лишилась змонтована тека" || ok "після перевірки нічого не змонтовано"
  fi
fi

[[ $fail -eq 0 ]] && echo "T33: усе зелене" || echo "T33: є помилки"
rl_done $fail
exit $fail
