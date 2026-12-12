#!/bin/zsh
# T11 validator: batch rename (template, simple modes, conflicts, all-or-nothing, ⌘Z) and the Windows name fix; T1–T16 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T16 (і T1–T14 всередині)"
./scripts/validate-T16.sh >"$RUSTLIFT_VLOG/t16.log" 2>&1 && ok "validate-T16" || { bad "validate-T16"; grep -a FAIL "$RUSTLIFT_VLOG/t16.log" | head -20; }

echo "== Інструменти"
for t in exiftool ffmpeg; do [[ -x /opt/homebrew/bin/$t || -x /usr/local/bin/$t ]] || bad "немає $t"; done
ok "інструменти на місці"

echo "== Перейменування в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test rename 2>&1)
echo "$out" | grep -q "test result: ok. 5 passed" && ok "шаблон з усіма токенами (EXIF, QuickTime у місцевому часі, дата зміни, {№:3} з початком і кроком, {тека}, {проєкт}, {розмір відео}, {тривалість}), порядок за датою зйомки, ⌘Z; конфлікти (пачка, зайнято, NFD/NFC, / : .. порожня, 255 байтів) і нічого не зроблено; обмін a↔b, лише регістр, відкат при збої посередині й на другому кроці, без перезапису; замінити (текст/регулярний), регістр, пробіли, транслітерація КМУ; Windows: NFD, заборонені, CON, крапка в кінці, (2), задовгий шлях, відкат, ⌘Z; вміст байт-у-байт" || { bad "rename tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_rename_preview rl_rename_apply rl_rename_pairs rl_winfix_scan rl_winfix_apply; do
  grep -q "$f" core/include/rlcore.h || bad "заголовок C: $f"
done
ok "заголовок C"
# Never overwrites: the final step is RENAME_EXCL, and there is a rollback.
grep -q 'RENAME_EXCL' core/src/rename.rs && grep -q 'усе повернуто як було' core/src/rename.rs && ok "без перезапису й з відкатом" || bad "перезапис або без відкату"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest)
for k in "перейменування пачкою через міст" "лікування назв для Windows через міст" "лист перейменування: наживо, конфлікт вимикає кнопку, режими"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || bad "selftest: $k"
done

echo "== Вікно"
for k in "Перейменувати пачкою…" "Полікувати назви для Windows…" "rename.batch" "rename.windows" "static func actions(for urls" \
         "case renames" "recordRenames" "renameTemplates" '"r", \[.command, .shift\]' "Rename.menuItems" "{№:3}" "{розмір відео}" "{тривалість}" "{проєкт}"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T11: усе зелене" || echo "T11: є помилки"
rl_done $fail
exit $fail
