#!/bin/zsh
# T21 validator: send to Telegram and Google Drive; T1–T20 still green. Throwaway folders and settings only.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t21)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
trap 'rm -rf "$snap"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T20 (і T1–T19 всередині)"
  ./scripts/validate-T20.sh >"$RUSTLIFT_VLOG/t20.log" 2>&1 && ok "validate-T20" || { bad "validate-T20"; grep -a FAIL "$RUSTLIFT_VLOG/t20.log" | head -20; }
fi
drive0=$(sum "$sup/drive.json")

echo "== Через вікно без кліків (rclone на тимчасовий локальний Drive, без мережі)"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "Google Drive: теки читаються" "Відправити ▸: Telegram першим" "правий клік: меню коротке" "палітра: кожна дія реєстру"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }

echo "== Вікно"
for k in "func launchSpec" "auth?state=" 'y\ny\nn' "profile-directory" "class DrivePicker" "Google Drive…" "Telegram…" \
         "func accountsTab" "Переввійти в Google Drive" "func sharesFolder"; do
  grep -rqF -- "$k" app/ && ok "$k" || bad "$k"
done
[[ $(sum "$sup/drive.json") == "$drive0" ]] && ok "справжній drive.json не змінено" || bad "drive.json змінено"

trash0=$(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ')
echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done

[[ $(ls -A ~/.Trash 2>/dev/null | wc -l | tr -d ' ') == "$trash0" ]] && ok "справжній Смітник не чіпали" || bad "у Смітнику змінилась кількість (могла бути твоя дія)"

echo
[[ $fail -eq 0 ]] && echo "T21: усе зелене" || echo "T21: є помилки"
rl_done $fail
exit $fail
