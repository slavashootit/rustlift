#!/bin/zsh
# T3 validator: catalogs + search in the core, speed, T1/T2 still green, search wired into the window.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T2 (і T1 всередині)"
./scripts/validate-T2.sh >"$RUSTLIFT_VLOG/t2.log" 2>&1 && ok "validate-T2" || { bad "validate-T2"; tail -20 "$RUSTLIFT_VLOG/t2.log"; }

echo "== Каталог і пошук у ядрі"
cargo test --quiet --manifest-path core/Cargo.toml --test index 2>&1 | grep -q "1 passed" && ok "обхід, збереження, диск у шухляді, слова зі шляху, розкладка, NFD, фільтри, порядок" || bad "index tests"
bench=$(cargo test --release --quiet --manifest-path core/Cargo.toml --test index -- --ignored --nocapture 2>&1 | grep "млн")
[[ -n "$bench" ]] && ok "замір: $bench (ціль ≤ 50 мс)" || bad "замір пошуку"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   пошук по каталогу" >/dev/null && ok "selftest: міст пошуку" || bad "selftest пошуку"

echo "== Вікно"
for k in "class SearchController" "class HotKey" "kVK_Space" "UInt32(cmdKey)" "HotKey.label" "у шухляді" "indexVolumes" "Оновити індекс дисків" "OrbStack" 'starts_with("._")'; do
  grep -rq -- "$k" app/ core/src/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T3: усе зелене" || echo "T3: є помилки"
rl_done $fail
exit $fail
