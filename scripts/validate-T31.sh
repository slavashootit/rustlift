#!/bin/zsh
# T31 validator: audio speed change (both pitch modes, every format) and the menu entry. Run after build.sh.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test speed --test convert 2>&1) && ok "ядро: тривалість, тон у двох режимах, той самий формат, оригінал цілий" || { bad "tests"; echo "$out" | tail -30; }
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   швидкість T31" >/dev/null && ok "selftest: меню" || bad "selftest T31"

[[ $fail -eq 0 ]] && echo "T31: усе зелене" || echo "T31: є помилки"
rl_done $fail
exit $fail
