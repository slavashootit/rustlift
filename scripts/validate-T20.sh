#!/bin/zsh
# T20 validator: folding sidebar sections, «add to sidebar», Mac keys and icons in the right click; T1–T19 still green. Throwaway folders and settings only.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t20)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
trap 'rm -rf "$snap"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T19 (і T1–T18 всередині)"
  ./scripts/validate-T19.sh >"$RUSTLIFT_VLOG/t19.log" 2>&1 && ok "validate-T19" || { bad "validate-T19"; grep -a FAIL "$RUSTLIFT_VLOG/t19.log" | head -20; }
fi

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "бічне меню: розділ згортається" "правий клік: ⌘⇧C / ⌘⇧X / ⌘R" "клавіші: жодне сполучення не зайняте двічі" "правий клік: меню коротке"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }

echo "== Вікно"
for k in "func toggleFold" "chevron.right" "Додати в бічне меню" "func keyedItem" "enum CtxIcons" '("c", \[.command, .shift\])' '("x", \[.command, .shift\])' \
         '("r", \[.command\])' "case 96: transferToOther(.copy)" "case 97: transferToOther(.move)"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

trash0=$(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ')
echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done

[[ $(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ') == "$trash0" ]] && ok "справжній Смітник не чіпали" || bad "у Смітнику змінилась кількість (могла бути твоя дія)"

echo
[[ $fail -eq 0 ]] && echo "T20: усе зелене" || echo "T20: є помилки"
rl_done $fail
exit $fail
