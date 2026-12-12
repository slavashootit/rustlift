#!/bin/zsh
# T2 validator: media probe tests, T1 still green, media wiring present.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T1 (база не зламана)"
./scripts/validate-T1.sh >"$RUSTLIFT_VLOG/t1.log" 2>&1 && ok "validate-T1" || { bad "validate-T1"; tail -20 "$RUSTLIFT_VLOG/t1.log"; }

echo "== Відео-дані в ядрі"
cargo test --quiet --manifest-path core/Cargo.toml --test media 2>&1 | grep -q "1 passed" && ok "media: кліп, поворот, NFD, кеш, зіпсований файл" || bad "media tests"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   відео-дані" >/dev/null && ok "selftest probe" || bad "selftest probe"

echo "== Вікно"
for k in '"dur", "Трив."' '"res", "Кадр"' '"fps", "fps"' '"codec", "Кодек"' "startProbing" "case list, media, grid" "nameMedia" "class ScrubThumb" "generateCGImagesAsynchronously" "сумарно"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T2: усе зелене" || echo "T2: є помилки"
rl_done $fail
exit $fail
