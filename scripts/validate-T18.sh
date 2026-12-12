#!/bin/zsh
# T18 validator: full path, mouse, column presets; T1–T17 still green. Throwaway folders and settings only.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t18)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
trap 'rm -rf "$snap"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T17 (і T1–T16 всередині)"
  ./scripts/validate-T17.sh >"$RUSTLIFT_VLOG/t17.log" 2>&1 && ok "validate-T17" || { bad "validate-T17"; grep -a FAIL "$RUSTLIFT_VLOG/t17.log" | head -20; }
fi

echo "== Ядро: розділ ui"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test ui --test settings 2>&1)
[[ $(echo "$out" | grep -c "test result: ok") -eq 2 ]] && echo "$out" | grep -q "ok. 4 passed" && ok "ui (4) і settings (7)" || { bad "тести ui/settings"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "адреса: клік на порожньому" "колонки: ширина «Назви»" "колонки: типово" "колонки: пресети" "мишка: Назад/Вперед"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }
/Applications/Rustlift.app/Contents/MacOS/Rustlift --snapshot-t18 "$snap/t18" 2>/dev/null
for p in columns path; do [[ -s "$snap/t18-$p.png" ]] && ok "знімок: $p" || bad "знімок $p"; done
/Applications/Rustlift.app/Contents/MacOS/Rustlift --snapshot-settings "$snap/set" 2>/dev/null
[[ -s "$snap/set-mouse.png" ]] && ok "знімок налаштувань: Мишка" || bad "знімок Мишка"

echo "== Вікно"
for k in "class PathField" "func showPathField" "Копіювати повний шлях" "otherMouseDown" "hasPreciseScrollingDeltas" "func columnsMenu" \
         "sizeToFitWidthOfColumn" "Зберегти як новий пресет" "Logi Options+" "noColumnAutoresizing"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done

echo
[[ $fail -eq 0 ]] && echo "T18: усе зелене" || echo "T18: є помилки"
rl_done $fail
exit $fail
