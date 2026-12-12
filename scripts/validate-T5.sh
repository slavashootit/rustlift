#!/bin/zsh
# T5 validator: disk space map and "move off the Mac" advice; T1–T4 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T4 (і T1–T3 всередині)"
./scripts/validate-T4.sh >"$RUSTLIFT_VLOG/t4.log" 2>&1 && ok "validate-T4" || { bad "validate-T4"; grep -a FAIL "$RUSTLIFT_VLOG/t4.log" "$RUSTLIFT_VLOG/t3.log" | head -20; }

echo "== Місце в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test space -- --nocapture 2>&1)
echo "$out" | grep -q "test result: ok" && ok "розміри тек, вид, «ще N», каталог без диска, поради" || { bad "space tests"; echo "$out" | tail -20; }
bench=$(echo "$out" | grep "замір дерева")
[[ -n "$bench" ]] && ok "$bench" || bad "замір дерева"
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   місце на диску" >/dev/null && ok "selftest: міст місця" || bad "selftest місця"

echo "== Вікно"
for k in "class SpaceWindow" "class Treemap" "Винести з Мака" "норма 100 ГБ" "Core.spaceTree" "Core.spaceAdvice" "transfer(" '"m", [.command, .shift]' "у шухляді"; do
  grep -rqF -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T5: усе зелене" || echo "T5: є помилки"
rl_done $fail
exit $fail
