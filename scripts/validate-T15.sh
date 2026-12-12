#!/bin/zsh
# T15 validator: «Налаштуй під себе» — settings model, features that switch off everywhere, sidebar/toolbar/context
# customization, accents and the light theme; T1–T16 still green (via T13).
# Never touches the real settings.json, projects.json, history.json or volumes.json: everything uses throwaway files.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t15)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json; do before[$f]=$(sum "$sup/$f"); done
cleanup() {
  # Never leave helpers behind, even when something failed half-way.
  pkill -f "Rustlift.app/Contents/MacOS/Rustlift --s" 2>/dev/null
  pkill -f "RUSTLIFT_SNAPSHOT_WINDOW" 2>/dev/null
  rm -rf "$snap"
}
trap cleanup EXIT INT TERM

echo "== T13 (і T1–T16 всередині)"
./scripts/validate-T13.sh >"$RUSTLIFT_VLOG/t13.log" 2>&1 && ok "validate-T13" || { bad "validate-T13"; grep -a FAIL "$RUSTLIFT_VLOG/t13.log" | head -20; }

echo "== Модель налаштувань у ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test settings 2>&1)
echo "$out" | grep -q "test result: ok. 7 passed" && ok "типові = як до T15; нормалізація (порядок користувача, повтори й невідомі геть, бракує — на своє місце, межі шрифту й панелей); міграція з версії 1 (hex-акцент, hidden_sections, disabled) і запис у новій схемі; пошкоджений файл → типові + .broken-; новіший файл читається й не перезаписується; атомарний запис; контраст: 7 акцентів ≥ 4,5:1 у темній і світлій (тло, панелі), текст на акценті, світлі ролі тексту" || { bad "settings tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_settings_open rl_settings_save rl_settings_defaults rl_settings_palette; do
  grep -q "char \*$f(" core/include/rlcore.h || bad "заголовок C: $f"
done
ok "заголовок C"

echo "== Через вікно без кліків"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "налаштування: зберігаються, пошкоджений файл не ламає старт" "налаштування: вимкнена фішка зникає з меню й не працює у фоні" \
         "налаштування: прибрана з меню тека лишається на диску"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }
/Applications/Rustlift.app/Contents/MacOS/Rustlift --snapshot-settings "$snap/set" 2>/dev/null
for p in sidebar toolbar features look look-light main-light; do
  [[ -s "$snap/set-$p.png" ]] && ok "знімок налаштувань: $p" || bad "знімок $p"
done
# The real window (NSToolbar included), light theme + other accent, and with features off; throwaway settings.
echo '{"version":2,"look":{"theme":"light","accent":"sky"}}' > "$snap/light.json"
echo '{"version":2,"look":{"accent":"rose","density":"compact","panes":1},"features":{"media":false,"shelf":false,"dupes":false}}' > "$snap/off.json"
echo '{"version":2}' > "$snap/change.json"
for v in light off change; do
  # «change»: the look and two features change while the app runs (the live rebuild path).
  [[ $v == change ]] && export RUSTLIFT_SNAPSHOT_CHANGE=1 || unset RUSTLIFT_SNAPSHOT_CHANGE
  RUSTLIFT_SETTINGS="$snap/$v.json" RUSTLIFT_SNAPSHOT_WINDOW="$snap/win-$v.png" /Applications/Rustlift.app/Contents/MacOS/Rustlift >/dev/null 2>&1 &
  pid=$!
  for i in {1..40}; do kill -0 $pid 2>/dev/null || break; sleep 0.5; done
  kill $pid 2>/dev/null
  [[ -s "$snap/win-$v.png" ]] && ok "справжнє вікно з NSToolbar: $v" || bad "вікно $v"
done
unset RUSTLIFT_SNAPSHOT_CHANGE
grep -q '"theme": "light"' "$snap/change.json" && grep -q '"shelf": false' "$snap/change.json" && ok "зміна на ходу записана в (тимчасовий) файл налаштувань" || bad "зміна на ходу не записалась"

echo "== Вікно"
for k in "class SettingsWindow" "Бічне меню" "Кнопки" "Фішки" "Вигляд" "Повернути як було" "runCustomizationPalette" "NSToolbarDelegate" \
         "autosavesConfiguration = false" "enum Feature" "static func visible" "static func palette" "static func buildMenu" "Прибрати з меню" \
         "rustliftSidebar" "func moveSection" "func reorder" "add(folders:" "Prefs.on(.media)" "Prefs.on(.assistant)" "Prefs.on(.claude)" \
         "Prefs.on(.archives)" "Prefs.on(.eject)" "Prefs.on(.space)" "func pause()" "live.stop()" "T.row(" "reduceMotion" '",", \[.command\]' \
         '"2", \[.command, .option\]' "Як у системі" "Світла"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo "== Файли користувача"
for f in settings.json projects.json history.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done
cleanup
pgrep -f "Rustlift.app/Contents/MacOS/Rustlift --s" >/dev/null && bad "лишився допоміжний процес" || ok "допоміжних процесів не лишилось"

echo
[[ $fail -eq 0 ]] && echo "T15: усе зелене" || echo "T15: є помилки"
rl_done $fail
exit $fail
