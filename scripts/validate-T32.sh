#!/bin/zsh
# T32 validator: voice, minus, drums, noise removal (real models) and the menu. Run after build.sh.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

out=$(cargo test --release --manifest-path core/Cargo.toml --test stems --test convert --test convert25 --test palette 2>&1) && ok "ядро: чотири функції на моделях, нові файли, оригінал цілий, меню" || { bad "tests"; echo "$out" | tail -30; }
echo "$out" | grep -q SKIP && bad "рушій доріжок не встановлено"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   доріжки T32" >/dev/null && ok "selftest: меню" || bad "selftest T32"

[[ $fail -eq 0 ]] && echo "T32: усе зелене" || echo "T32: є помилки"
rl_done $fail
exit $fail
