#!/bin/zsh
# T26 validator: розвантаження картки камери — only clips (video flat, photos → «фото»), xxHash64 read-back check,
# history (second run copies nothing), name clashes, «можна форматувати»; T1–T24 still green.
# Live runs use ONLY disk images this script makes itself (hdiutil, in a temp folder). Real cards and KINGSTON are
# never touched; the real offload.json is never written (RUSTLIFT_OFFLOAD_HISTORY points into the temp folder).
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
T=$(mktemp -d -t rustlift-t26)
export RUSTLIFT_TEST_DIR="$T"
export RUSTLIFT_OFFLOAD_IMAGES=1
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json offload.json; do before[$f]=$(sum "$sup/$f"); done
trash0=$(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ')
cleanup() {
  hdiutil info | awk -v d="$T" '/^image-path/{p=($3 ~ d)} p && /^\/dev\/disk[0-9]+[ \t]/{print $1}' | while read dev; do hdiutil detach -force -quiet "$dev"; done
  rm -rf "$T"
}
trap cleanup EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T24 (і T1–T23 всередині)"
  ./scripts/validate-T24.sh >"$RUSTLIFT_VLOG/t24.log" 2>&1 && ok "validate-T24" || { bad "validate-T24"; grep -a FAIL "$RUSTLIFT_VLOG/t24.log" | head -20; }
else
  ./build.sh >"$RUSTLIFT_VLOG/build.log" 2>&1 && ok "build.sh" || { bad "build.sh"; tail -20 "$RUSTLIFT_VLOG/build.log"; }
fi

echo "== Ядро: cargo test --test offload"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test offload 2>&1)
if echo "$out" | grep -q "test result: ok"; then
  n=$(echo "$out" | grep -o "[0-9]* passed" | head -1 | cut -d' ' -f1)
  (( n >= 12 )) && ok "тести ядра ($n)" || bad "замало тестів ядра: $n (треба ≥ 12)"
else bad "тести ядра"; echo "$out" | tail -30; fi

echo "== Образи карток"
mk() { # name fs size → mount point
  hdiutil create -quiet -size "$3" -fs "$2" -volname "$1" -o "$T/$1.dmg" || return 1
  mkdir -p "$T/mnt/$1"
  hdiutil attach -quiet -nobrowse -mountpoint "$T/mnt/$1" "$T/$1.dmg" || return 1
  echo "$T/mnt/$1"
}
put() { mkdir -p "${1:h}"; head -c "$2" /dev/urandom > "$1"; }
S=$(mk Untitled ExFAT 64m) && D=$(mk DJICARD "MS-DOS FAT32" 64m) && K=$(mk TESTDEST ExFAT 128m) \
  && ok "образи: Sony (exFAT), DJI (FAT32), ціль (exFAT)" || { bad "hdiutil"; rl_done 1; exit 1; }
# Sony: clips + photos from two DCIM folders with the same name; proxies, thumbnails, XML, BIN — not clips.
put "$S/PRIVATE/M4ROOT/CLIP/C0001.MP4" 3000000; put "$S/PRIVATE/M4ROOT/CLIP/C0001M01.XML" 2000
put "$S/PRIVATE/M4ROOT/CLIP/C0002.MP4" 2500000; put "$S/PRIVATE/M4ROOT/CLIP/C0002M01.XML" 2000
put "$S/PRIVATE/M4ROOT/SUB/C0001S03.MP4" 400000; put "$S/PRIVATE/M4ROOT/THMBNL/C0001T01.JPG" 9000
put "$S/PRIVATE/M4ROOT/MEDIAPRO.XML" 3000; put "$S/PRIVATE/M4ROOT/STATUS.BIN" 512
put "$S/DCIM/100MSDCF/DSC00001.JPG" 600000; put "$S/DCIM/100MSDCF/DSC00001.ARW" 1200000
put "$S/DCIM/101MSDCF/DSC00001.JPG" 610000
touch -t 202612051030 "$S/PRIVATE/M4ROOT/CLIP/C0001.MP4"
# DJI: MP4 yes, LRV/SRT no, JPG/DNG → фото.
put "$D/DCIM/100MEDIA/DJI_0001.MP4" 2800000; put "$D/DCIM/100MEDIA/DJI_0001.LRV" 300000
put "$D/DCIM/100MEDIA/DJI_0001.SRT" 4000; put "$D/DCIM/100MEDIA/DJI_0002.JPG" 500000
put "$D/DCIM/100MEDIA/DJI_0002.DNG" 900000; put "$D/MISC/THM/100/DJI_0001.THM" 8000
cardsum() { (cd "$1" && find . -type f ! -path './.*' ! -name '._*' -exec shasum {} + | sort); }
sonyBefore=$(cardsum "$S"); djiBefore=$(cardsum "$D")

export RUSTLIFT_OFFLOAD_HISTORY="$T/history.json"
ex() { cargo run --quiet --release --manifest-path core/Cargo.toml --example offload -- "$@" 2>&1; }

echo "== Розвантаження з образів (приклад ядра)"
r1=$(ex run "$S" "$K/sony")
echo "$r1" | grep -q '"safe_to_format":true' && ok "Sony: можна форматувати" || { bad "Sony: safe_to_format"; echo "$r1" | tail -5; }
got=$(cd "$K/sony" 2>/dev/null && find . -type f ! -name '._*' | sort | tr '\n' ' ')
want="./C0001.MP4 ./C0002.MP4 ./фото/DSC00001 2.JPG ./фото/DSC00001.ARW ./фото/DSC00001.JPG "
[[ "$(echo $got | iconv -f utf-8-mac -t utf-8 2>/dev/null || echo $got) " == "$want" || "$got" == "$want" ]] \
  && ok "Sony: лише кліпи, пласко, фото в «фото», однакові назви не злились" || bad "Sony: у цілі «$got», треба «$want»"
for f in C0001.MP4 C0002.MP4; do
  [[ $(sum "$S/PRIVATE/M4ROOT/CLIP/$f") == $(sum "$K/sony/$f") ]] && ok "Sony $f: байт-у-байт" || bad "Sony $f відрізняється"
done
[[ $(stat -f %m "$S/PRIVATE/M4ROOT/CLIP/C0001.MP4") == $(stat -f %m "$K/sony/C0001.MP4") ]] && ok "дата зміни як на картці" || bad "дата зміни не збережена"
r2=$(ex run "$D" "$K/dji")
echo "$r2" | grep -q '"safe_to_format":true' && ok "DJI: можна форматувати" || bad "DJI: safe_to_format"
[[ -f "$K/dji/DJI_0001.MP4" && -f "$K/dji/фото/DJI_0002.JPG" && -f "$K/dji/фото/DJI_0002.DNG" && ! -e "$K/dji/DJI_0001.LRV" && ! -e "$K/dji/DJI_0001.SRT" ]] \
  && ok "DJI: MP4 + фото, без LRV/SRT/THM" || bad "DJI: склад цілі $(cd $K/dji && find . -type f ! -name '._*' | tr '\n' ' ')"
# ._* on exFAT come from macOS itself (com.apple.provenance, cannot be removed; Finder makes them too) — not checked.
[[ -z $(find "$K" -name '.rloffload-*' 2>/dev/null) ]] && ok "у цілі нема недописаних .part" || bad "у цілі .part: $(find "$K" -name '.rloffload-*')"

echo "== Повторне підключення"
r3=$(ex plan "$S" "$K/sony")
echo "$r3" | grep -q '"to_copy":0' && ok "той самий план: 0 нових" || { bad "повторний план не порожній"; echo "$r3" | tail -3; }
r4=$(ex plan "$S" "$K/other")
echo "$r4" | grep -q '"to_copy":0' && ok "історія: уже розвантажене в іншу теку не копіюється" || bad "історія не спрацювала"
put "$S/PRIVATE/M4ROOT/CLIP/C0003.MP4" 1500000
r5=$(ex run "$S" "$K/sony")
echo "$r5" | grep -q '"copied":1' && [[ -f "$K/sony/C0003.MP4" ]] && ok "нова картка-дозапис: скопійовано лише C0003" || { bad "дозапис"; echo "$r5" | tail -3; }
sonyBefore=$(cardsum "$S")

echo "== Картки не змінились"
[[ "$(cardsum "$S")" == "$sonyBefore" ]] && ok "Sony: файли й хеші ті самі" || bad "картку Sony змінено"
[[ "$(cardsum "$D")" == "$djiBefore" ]] && ok "DJI: файли й хеші ті самі" || bad "картку DJI змінено"

echo "== Через вікно без кліків"
snap="$RUSTLIFT_VLOG/t26-snap"; mkdir -p "$snap"
st=$(RUSTLIFT_OFFLOAD_HISTORY="$T/h2.json" /Applications/Rustlift.app/Contents/MacOS/Rustlift --offload-selftest "$S" "$K/win" "$snap" 2>&1)
for k in "впізнано: Sony" "банер" "план у вікні" "картка зайнята під час копіювання" "розвантажено" "можна форматувати" "повторно: усе вже розвантажено"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep -a "$k"; }
done
echo "$st" | grep -q "offload selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep -a FAIL; }
for p in banner window-plan window-run window-done; do
  [[ -s "$snap/$p.png" ]] && ok "знімок $p.png" || bad "нема знімка $p.png"
done

echo "== Межі"
for f in core/src/offload.rs app/Offload.swift core/tests/offload.rs core/examples/offload.rs; do [[ -f $f ]] && ok "$f" || bad "нема $f"; done
grep -q "pub mod offload;" core/src/lib.rs && ok "lib.rs: mod offload" || bad "lib.rs без mod offload"
grep -q "rl_offload_start" core/include/rlcore.h && ok "rlcore.h: rl_offload_*" || bad "rlcore.h"
grep -q "offload" app/App.swift && ok "App.swift: гачок" || bad "App.swift без гачка"
grep -q "F_NOCACHE" core/src/offload.rs && ok "звірка повз кеш (F_NOCACHE)" || bad "нема F_NOCACHE"
! grep -v "part\|test" core/src/offload.rs | grep -qE "remove_file|remove_dir|diskutil (erase|eject|unmount|partition)|newfs" && ok "ядро не видаляє й не форматує (крім свого .part)" || bad "у offload.rs є видалення/форматування"

echo "== Файли користувача"
for f in settings.json projects.json offload.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done
[[ $(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ') == "$trash0" ]] && ok "справжній Смітник не чіпали" || bad "у Смітнику змінилась кількість (могла бути твоя дія)"

echo
[[ $fail -eq 0 ]] && echo "T26: усе зелене" || echo "T26: є помилки"
rl_done $fail
exit $fail
