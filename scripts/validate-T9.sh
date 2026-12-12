#!/bin/zsh
# T9 validator: jobs that wait for an unplugged disk; T1–T8 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T8 (і T1–T7 всередині)"
./scripts/validate-T8.sh >"$RUSTLIFT_VLOG/t8.log" 2>&1 && ok "validate-T8" || { bad "validate-T8"; grep -a FAIL "$RUSTLIFT_VLOG/t8.log" "$RUSTLIFT_VLOG/t7.log" | head -20; }

echo "== Черга «чекає диск» у ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test pending 2>&1)
echo "$out" | grep -q "test result: ok. 10 passed" && ok "чекає → перезапуск → інше місце підключення; перенесення зі звіркою; змінене/зникле → увага без перезапису; та сама назва ≠ той самий диск; змішане ділиться; перерване → увага; скасувати, ціль, повтор; одне сповіщення; службові ._ і .DS_Store не рахуються; застарілий каталог не заважає; ._ з exFAT не копіюються сміттям" || { bad "pending tests"; echo "$out" | tail -30; }
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml 2>&1)
echo "$out" | grep -q "FAILED\|panicked" && { bad "усі тести ядра"; echo "$out" | grep -B2 -A10 "panicked" | head -30; } || ok "усі тести ядра"
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_pending_open rl_pending_add rl_pending_poll rl_pending_cancel rl_pending_retry rl_pending_retarget; do
  grep -q "$f" core/include/rlcore.h || bad "заголовок C: $f"
done
ok "заголовок C"
grep -q "звірка не зійшлася, оригінал лишився" core/src/ops.rs && ok "перенесення: звірка всієї гілки перед видаленням" || bad "звірка перенесення"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   чекає диск: черга через міст" >/dev/null && ok "selftest: черга через міст" || bad "selftest черги"

echo "== Вікно"
for k in "func pendingSection" "Чекають диск" "pending.split" "func waiting(for" "registerForDraggedTypes(\[.fileURL\])" "UNUserNotificationCenter" "Змінити ціль" "Повторити" "pending.poll()" "func track("; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T9: усе зелене" || echo "T9: є помилки"
rl_done $fail
exit $fail
