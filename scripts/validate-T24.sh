#!/bin/zsh
# T24 validator: how Rustlift opens (tabs as at quit, Downloads after a Mac restart, equal halves); T1–T23 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t24)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
trap 'rm -rf "$snap"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T23 (і T1–T22 всередині)"
  ./scripts/validate-T23.sh >"$RUSTLIFT_VLOG/t23.log" 2>&1 && ok "validate-T23" || { bad "validate-T23"; grep -a FAIL "$RUSTLIFT_VLOG/t23.log" | head -20; }
fi

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "запуск: вкладки обох панелей"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }
for k in "kern.boottime" "KERN_BOOTTIME" "session.left" "func saveSession" "split.bounds.width * 0.5"; do
  grep -rqF -- "$k" app/ && ok "$k" || bad "$k"
done

trash0=$(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ')
echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done

[[ $(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ') == "$trash0" ]] && ok "справжній Смітник не чіпали" || bad "у Смітнику змінилась кількість (могла бути твоя дія)"

echo
[[ $fail -eq 0 ]] && echo "T24: усе зелене" || echo "T24: є помилки"
rl_done $fail
exit $fail
