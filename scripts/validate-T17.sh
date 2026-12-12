#!/bin/zsh
# T17 validator: the ⌘K palette (ranking in the core, actions from the T15 registry, context first, features off,
# running actions through it); T1–T16 still green (via T15). Throwaway folders and settings only.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t17)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
cleanup() {
  pkill -f "Rustlift.app/Contents/MacOS/Rustlift --s" 2>/dev/null
  rm -rf "$snap"
}
trap cleanup EXIT INT TERM

echo "== T15 (і T1–T16 всередині)"
./scripts/validate-T15.sh >"$RUSTLIFT_VLOG/t15.log" 2>&1 && ok "validate-T15" || { bad "validate-T15"; grep -a FAIL "$RUSTLIFT_VLOG/t15.log" | head -20; }

echo "== Ранжування в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test palette 2>&1)
echo "$out" | grep -q "test result: ok. 4 passed" && ok "порожній запит: контекст → нещодавні → реєстр; літери, розкладка (озп, dbqv), синоніми (джпг, eject, unzip, тг, видалити), кілька слів, нема збігу, літери по порядку, NFD; контекст і нещодавні піднімають рівні збіги, кращий текст вище контексту; ліміт і стабільний порядок" || { bad "palette tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
grep -q "char \*rl_palette_rank(" core/include/rlcore.h && ok "заголовок C" || bad "заголовок C: rl_palette_rank"

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "палітра: кожна дія реєстру має назву й групу" "палітра: контекст першим, розкладка, синоніми, нема збігу → помічник" \
         "палітра: вимкнена фішка не показується" "палітра: виконання через палітру (великі файли, zip, повторити)"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }
/Applications/Rustlift.app/Contents/MacOS/Rustlift --snapshot-palette "$snap/pal" 2>/dev/null
for p in empty query ask; do [[ -s "$snap/pal-$p.png" ]] && ok "знімок палітри: $p" || bad "знімок $p"; done

echo "== Вікно"
for k in "class PaletteController" "func showPalette" '"k", \[.command\]' "palette.show" "Запитати помічника" "Повторити: " "Відкрити в " \
         "announcementRequested" "T.reduceMotion" "insertNewline" "cancelOperation" "static func group(for id" "paletteRecent" "Prefs.on(a.feature)" \
         "Увімкнути" "func sortBy" "func addFolder" "Великі файли тут" "Перечитати диск"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo "== Шліфування (нічний пакет 11): усі пакети разом"
for k in "клавіші: жодне сполучення не зайняте двічі" "правий клік: меню коротке" "діалоги T6 без кліків" \
         "доступність: кожна кнопка бічного меню" "доступність: кнопка-значок натискається VoiceOver" "клавіатура: другорядні вікна закриваються Esc"; do
  echo "$st" | grep -a "OK   $k" >/dev/null && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep -a "$k"; }
done
# One chain at a time: while this run holds the lock, a second one must wait (it shared the app and logs before).
[[ -n "$RUSTLIFT_LOCK_HELD" ]] && ok "замок прогону взято (pid $RUSTLIFT_LOCK_HELD)" || bad "замок не взято"
( unset RUSTLIFT_LOCK_HELD RUSTLIFT_VLOG; zsh -c 'source scripts/lib/lock.sh; rl_lock; echo взяв' ) > "$snap/second.out" 2>&1 &
second=$!
sleep 3
kill $second 2>/dev/null; pkill -P $second 2>/dev/null; wait $second 2>/dev/null
grep -q "чекаю" "$snap/second.out" && ! grep -q "взяв" "$snap/second.out" && ok "другий прогін чекає, поки йде цей" || { bad "другий прогін не чекав"; cat "$snap/second.out"; }
# Logs of the nested validators are text (a NUL byte once made one read as binary and hid its FAIL lines).
nul=0; for f in "$RUSTLIFT_VLOG"/*.log; do [[ $(LC_ALL=C tr -dc '\000' < "$f" | wc -c) -gt 0 ]] && { nul=1; echo "нуль-байт у $f"; }; done
[[ $nul -eq 0 ]] && ok "журнали вкладених валідаторів — чистий текст ($(ls "$RUSTLIFT_VLOG" | wc -l | tr -d ' ') шт.)" || bad "нуль-байти в журналах"

echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done
cleanup
pgrep -f "Rustlift.app/Contents/MacOS/Rustlift --s" >/dev/null && bad "лишився допоміжний процес" || ok "допоміжних процесів не лишилось"

echo
[[ $fail -eq 0 ]] && echo "T17: усе зелене" || echo "T17: є помилки"
rl_done $fail
exit $fail
