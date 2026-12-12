#!/bin/zsh
# T28 validator: пошук без ШІ — слова, транслітерація, живий індекс; T27 (і T1–T26) still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T27 (і T1–T26, база не зламана)"
./scripts/validate-T27.sh >"$RUSTLIFT_VLOG/t27.log" 2>&1 && ok "validate-T27" || { bad "validate-T27"; tail -20 "$RUSTLIFT_VLOG/t27.log"; }

echo "== Ядро"
cargo test --quiet --manifest-path core/Cargo.toml --lib lexicon 2>&1 | grep -q "4 passed" && ok "лексикон: транслітерація, переклад, словник" || bad "lexicon tests"
cargo test --quiet --manifest-path core/Cargo.toml --test assistant 2>&1 | grep -q "7 passed" && ok "розбір: дні, формати, розмір і порядок словами" || bad "assistant tests"
cargo test --quiet --manifest-path core/Cargo.toml --test live 2>&1 | grep -q "1 passed" && ok "живий шар: новий файл знаходиться, видалений зникає, перескан очищає" || bad "live test"
cargo test --quiet --manifest-path core/Cargo.toml --test settings 2>&1 | grep -q "test result: ok" && ok "налаштування: Claude у пошуку типово вимкнено" || bad "settings tests"

echo "== Вікно"
for k in "func showSortMenu" "func showHistoryMenu" "search.history" "sortOverride" "onBatch" "func indexLive" "rl_index_live" "Шукаю:"; do
  grep -rq -- "$k" app/ core/include/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T28: усе зелене" || echo "T28: є помилки"
rl_done $fail
exit $fail
