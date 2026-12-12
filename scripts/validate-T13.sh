#!/bin/zsh
# T13 validator: navigation — ⌘P history jump, «Що змінилось», «Кошик збирання»; T1–T16 still green (via T12).
# Everything runs on throwaway folders; the real history.json / shelf.json are never touched.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
snap=$(mktemp -d -t rustlift-t13)
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
hist_before=$(sum "$sup/history.json"); shelf_before=$(sum "$sup/shelf.json")
cleanup() {
  # Never leave helpers behind, even when something failed half-way.
  pkill -f "Rustlift.app/Contents/MacOS/Rustlift --s" 2>/dev/null
  rm -rf "$snap"
}
trap cleanup EXIT INT TERM

echo "== T12 (і T1–T16 всередині)"
./scripts/validate-T12.sh >"$RUSTLIFT_VLOG/t12.log" 2>&1 && ok "validate-T12" || { bad "validate-T12"; grep -a FAIL "$RUSTLIFT_VLOG/t12.log" | head -20; }

echo "== Навігація в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test nav 2>&1)
echo "$out" | grep -q "test result: ok. 10 passed" && ok "історія: частота × свіжість, свіжіша при рівній частоті, нечіткий збіг (підпослідовність, ghj'rn → проєкт, NFD-запит і NFD-відвідини), переживає перезапуск, зниклі теки чистяться, відключений диск — «у шухляді», добір з каталогу (назва вище за шлях, без повторів); межі днів (сьогодні, вчора, тиждень з понеділка); службове (.DS_Store, Library, target, node_modules, кеші, приховані, ~\$, .app, тимчасові Rustlift); «що змінилось» на тестовому каталозі (групи за диском і текою, кількість, вчора, живі зміни без повторів, відключений диск не рахується); полиця (лише посилання, повтори й NFD, перезапуск, зниклий файл, посилання йде за перенесеним), полиця з відключеним диском → «у шухляді», а перенесення стає завданням «чекає диск» (T9)" || { bad "nav tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_nav_open rl_nav_visit rl_nav_jump rl_nav_changed rl_shelf_open rl_shelf_add rl_shelf_remove rl_shelf_clear rl_shelf_state rl_shelf_moved; do
  grep -q "char \*$f(" core/include/rlcore.h || bad "заголовок C: $f"
done
ok "заголовок C"

echo "== Через вікно без кліків (selftest і знімки)"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest)
for k in "навігація: історія й ⌘P через міст" "навігація: що змінилось сьогодні" "навігація: полиця переживає перезапуск і копіює сюди"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }
/Applications/Rustlift.app/Contents/MacOS/Rustlift --snapshot-nav "$snap/nav"
for p in jump shelf changes; do
  [[ -s "$snap/nav-$p.png" ]] && ok "знімок без кліків: $p" || bad "знімок $p"
done

echo "== Вікно"
for k in '"p", \[.command\]' '"b", \[.command, .shift\]' '"b", \[.command\]' "Перейти до теки" "Що змінилось" "Кошик збирання" \
         "nav.jump" "nav.back" "nav.forward" "changes.today" "changes.yesterday" "changes.week" "shelf.toggle" "shelf.add" "shelf.copy" "shelf.move" \
         "shelf.zip" "shelf.clear" "func navActions" "Скопіювати все сюди" "Перенести все сюди" "Стиснути в zip" "Очистити полицю" \
         "у шухляді" "rustliftHit" "FSEventStreamCreate" "Nav.visit" "pending.split" "shelf.moved"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo "== Файли користувача"
[[ $(sum "$sup/history.json") == "$hist_before" ]] && ok "справжня історія не змінена валідатором" || bad "history.json змінено"
[[ $(sum "$sup/shelf.json") == "$shelf_before" ]] && ok "справжня полиця не змінена валідатором" || bad "shelf.json змінено"
cleanup
pgrep -f "Rustlift.app/Contents/MacOS/Rustlift --s" >/dev/null && bad "лишився допоміжний процес" || ok "допоміжних процесів не лишилось"

echo
[[ $fail -eq 0 ]] && echo "T13: усе зелене" || echo "T13: є помилки"
rl_done $fail
exit $fail
