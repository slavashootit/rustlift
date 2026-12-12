#!/bin/zsh
# T19 validator: tabs between panes and windows, shelf on top, the trash; T1–T18 still green. Throwaway folders and settings only.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t19)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
trap 'rm -rf "$snap"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T18 (і T1–T17 всередині)"
  ./scripts/validate-T18.sh >"$RUSTLIFT_VLOG/t18.log" 2>&1 && ok "validate-T18" || { bad "validate-T18"; grep -a FAIL "$RUSTLIFT_VLOG/t18.log" | head -20; }
fi

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "вкладки: перетягування" "кошик збирання: смуга зверху" "смітник: порожній/скільки"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }

echo "== Вікно"
for k in "class TornWindow" "class TabStrip" "beginDraggingSession" "ua.slava.rustlift.tab" "shelfHeadDropped" "Смугою зверху" \
         "Повернути назад" "Видалити назавжди" "Очистити Смітник" ".Trashes" "trash-log.json" "Повний доступ до диска"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

trash0=$(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ')
echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done

[[ $(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ') == "$trash0" ]] && ok "справжній Смітник не чіпали" || bad "у Смітнику змінилась кількість (могла бути твоя дія)"

echo
[[ $fail -eq 0 ]] && echo "T19: усе зелене" || echo "T19: є помилки"
rl_done $fail
exit $fail
