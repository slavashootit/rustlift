#!/bin/zsh
# T30 validator: «Нова тека з виділеним»; T29 (і T1–T28) still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T29 (і T1–T28, база не зламана)"
./scripts/validate-T29.sh >"$RUSTLIFT_VLOG/t29.log" 2>&1 && ok "validate-T29" || { bad "validate-T29"; grep -E "^FAIL" "$RUSTLIFT_VLOG/t29.log" | head -20; }

echo "== Вікно (selftest у зібраному застосунку)"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest >"$RUSTLIFT_VLOG/self30.log" 2>&1
n=$(grep -c "^OK   T30" "$RUSTLIFT_VLOG/self30.log")
(( n == 3 )) && ok "selftest T30: $n перевірки зелені" || { bad "selftest T30: лише $n"; grep "T30" "$RUSTLIFT_VLOG/self30.log"; }

echo
[[ $fail -eq 0 ]] && echo "T30: усе зелене" || echo "T30: є помилки"
rl_done $fail
exit $fail
