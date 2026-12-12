#!/bin/zsh
# T4 (T9: offline hits now wait in the queue instead of being skipped)
# T4 validator: assistant rules in the core, bridge, UI wiring; T1–T3 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T3 (і T1, T2 всередині)"
./scripts/validate-T3.sh >"$RUSTLIFT_VLOG/t3.log" 2>&1 && ok "validate-T3" || { bad "validate-T3"; tail -20 "$RUSTLIFT_VLOG/t3.log"; }

echo "== Помічник у ядрі"
cargo test --quiet --manifest-path core/Cargo.toml --test assistant 2>&1 | grep -q "test result: ok" && ok "25 українських запитів: слова, вид (і документи, таблиці, архіви), дати, розмір, диск, дія, тека" || bad "assistant tests"
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   помічник" >/dev/null && ok "selftest: розбір через міст" || bad "selftest помічника"

echo "== Вікно"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   план від Claude без плашок" >/dev/null && ok "selftest: план Claude без chips" || bad "план Claude без chips"
for k in "Шукаю:" "func perform()" "askClaude" "Brain.plan" '"--model", "haiku"' "search.collect" "дочекаються диска" "/login"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T4: усе зелене" || echo "T4: є помилки"
rl_done $fail
exit $fail
