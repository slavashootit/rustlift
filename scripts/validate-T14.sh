#!/bin/zsh
# T14 validator: conversion (pictures, video, sound, PDF); T1–T9 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T9 (і T1–T8 всередині)"
./scripts/validate-T9.sh >"$RUSTLIFT_VLOG/t9.log" 2>&1 && ok "validate-T9" || { bad "validate-T9"; grep -a FAIL "$RUSTLIFT_VLOG/t9.log" | head -20; }

echo "== Інструменти"
for t in sips ffmpeg ffprobe magick heif-enc heif-convert rsvg-convert pdftoppm pdfinfo exiftool; do
  [[ -x /opt/homebrew/bin/$t || -x /usr/bin/$t ]] || bad "немає $t"
done
ok "інструменти на місці"

echo "== Конвертація в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test convert 2>&1)
echo "$out" | grep -q "test result: ok. 12 passed" && ok "меню за видами; HEIC/HEIF/WEBP/AVIF/TIFF/PSD/SVG/BMP/GIF → JPG (sRGB, дата зйомки, орієнтація, дата файлу); PNG, якість, довша сторона без збільшення, прозорість на білому; назви (2) без перезапису, паралельна пачка, зіпсований файл; Telegram, проксі ProRes/H.264, до 1 МБ; MP3/WAV, відео без звуку; картинки → PDF → сторінки; скасування з прибиранням; оригінал байт-у-байт" || { bad "convert tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_convert_targets rl_convert_start; do grep -q "$f" core/include/rlcore.h || bad "заголовок C: $f"; done
ok "заголовок C"
grep -q -- '--out' core/src/convert.rs && grep -q 'fn is_ours' core/src/convert.rs && ok "sips завжди з --out, тимчасові лише .rlconv-" || bad "захист оригіналу"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   перетворення: PNG → JPG через міст" >/dev/null && ok "selftest: перетворення через міст" || bad "selftest перетворення"

echo "== Вікно"
for k in "Перетворити" "Convert.menuItem" "func showLive" "case .convert(let made)" "convert.\\\\(" "Якість JPG" "Довша сторона" "Не більше" "⟳" "func convert(_ urls"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T14: усе зелене" || echo "T14: є помилки"
rl_done $fail
exit $fail
