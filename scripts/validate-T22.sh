#!/bin/zsh
# T22 validator: Rustlift instead of Finder, trash access button, dupes paths, shelf tiles, double click zoom; T1–T21 still green. Throwaway folders and settings only.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t22)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
trap 'rm -rf "$snap"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T21 (і T1–T20 всередині)"
  ./scripts/validate-T21.sh >"$RUSTLIFT_VLOG/t21.log" 2>&1 && ok "validate-T21" || { bad "validate-T21"; grep -a FAIL "$RUSTLIFT_VLOG/t21.log" | head -20; }
fi
viewer0=$(defaults read -g NSFileViewer 2>/dev/null)

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "Rustlift замість Finder" "подвійний клік по верхній смузі" "кошик збирання зверху: плитки" "правий клік: на порожньому місці" "мишка: Back/Forward MX Master"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }

echo "== Вікно"
for k in "NSFileViewer" "kAEMakeObjectsVisible" "func revealInFinder" "Відкрити налаштування доступу" "Privacy_AllFiles" "Перейти в теку" \
         "func menuNeedsUpdate" "class ShelfGrid" "func copyFiles" "AppleActionOnDoubleClick" "public.folder"; do
  grep -rqF -- "$k" app/ build.sh && ok "$k" || bad "$k"
done
[[ "$(defaults read -g NSFileViewer 2>/dev/null)" == "$viewer0" ]] && ok "системний переглядач тести не чіпали" || bad "NSFileViewer змінився"

trash0=$(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ')
echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done

[[ $(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ') == "$trash0" ]] && ok "справжній Смітник не чіпали" || bad "у Смітнику змінилась кількість (могла бути твоя дія)"

echo
[[ $fail -eq 0 ]] && echo "T22: усе зелене" || echo "T22: є помилки"
rl_done $fail
exit $fail
