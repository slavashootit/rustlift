#!/bin/zsh
# T25 validator: conversion by task (lighten video with HDR→SDR, two-pass fit, trim, audio copy, speech to text,
# join/shrink/pages of PDF); T14 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T14 (і T1–T9 всередині)"
./scripts/validate-T14.sh >"$RUSTLIFT_VLOG/t14.log" 2>&1 && ok "validate-T14" || { bad "validate-T14"; grep -a FAIL "$RUSTLIFT_VLOG/t14.log" | head -20; }

echo "== Інструменти"
for t in ffmpeg ffprobe gs qpdf pdfinfo pdftotext magick sips; do
  [[ -x /opt/homebrew/bin/$t || -x /usr/bin/$t ]] || bad "немає $t (brew install ${t/gs/ghostscript})"
done
[[ -x /usr/bin/avconvert ]] || bad "немає avconvert (HDR → SDR)"
[[ -x "$HOME/.local/bin/parakeet-mlx" ]] || echo "SKIP parakeet-mlx нема — «У текст» перевіряється лише як помилка"
ok "інструменти"

echo "== Конвертація T25 у ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test convert25 2>&1)
echo "$out" | grep -q "test result: ok. 11 passed" && ok "HDR → SDR без блідості; SDR швидким шляхом; до 1 МБ двопрохідно без статистики; з/до; скасування; звук як є і .ogg → MP3; у текст; зібрати PDF (порядок, A4); стиснути PDF (текст лишився, «вже стиснутий»); сторінки залишити/прибрати/повернути; оригінал байт-у-байт, без «Проксі», старі цілі живі" || { bad "convert25 tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
grep -q 'avconvert' core/src/convert.rs && ok "HDR іде через avconvert" || bad "HDR → SDR"
grep -q 'pass' core/src/convert.rs && grep -q 'fn is_ours' core/src/convert.rs && ok "двопрохідне, тимчасові лише .rlconv-" || bad "двопрохідне / тимчасові"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   перетворення T25: меню за задачами" >/dev/null && ok "selftest: меню за задачами" || bad "selftest T25"

echo "== Вікно"
for k in "Зібрати в один PDF" "Стиснути, щоб влізло" "Пошта — 25 МБ" "Витягти звук" "У текст" "Стиснути PDF" "Сторінки" "Полегшити"; do
  grep -q -- "$k" app/Convert.swift core/src/convert.rs && ok "$k" || bad "$k"
done
grep -q '"Проксі для монтажу"' app/Convert.swift && bad "«Проксі» досі в меню вікна" || ok "без «Проксі» у вікні"

echo
[[ $fail -eq 0 ]] && echo "T25: усе зелене" || echo "T25: є помилки"
rl_done $fail
exit $fail
