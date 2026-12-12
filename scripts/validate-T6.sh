#!/bin/zsh
# T6 validator: projects (two-place workspaces) and smart folders; T1–T5 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T5 (і T1–T4 всередині)"
./scripts/validate-T5.sh >"$RUSTLIFT_VLOG/t5.log" 2>&1 && ok "validate-T5" || { bad "validate-T5"; grep -a FAIL "$RUSTLIFT_VLOG/t5.log" "$RUSTLIFT_VLOG/t4.log" "$RUSTLIFT_VLOG/t3.log" | head -20; }

echo "== Проєкти в ядрі"
out=$(cargo test --quiet --manifest-path core/Cargo.toml --test projects 2>&1)
echo "$out" | grep -q "test result: ok" && ok "витяг з CLAUDE.md, звірка з каталогом, назви, злиття, розумні теки, свіжість" || { bad "projects tests"; echo "$out" | tail -25; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   проєкти" >/dev/null && ok "selftest: міст проєктів" || bad "selftest проєктів"

echo "== Вікно"
for k in "Розумні теки" "favoritesSection" "Прибрати з улюблених" "func setTabs" "Зберегти як розумну теку" "rightMouseDown" "Взяти улюблені з ForkLift" "ForkLift.favourites" "RENDER_DIRS" "Core.projectsLoad" "у шухляді" "func copyCommand" "func pasteCommand" "writeObjects(urls" "func selectedFiles"; do
  grep -rqF -- "$k" app/ core/src/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T6: усе зелене" || echo "T6: є помилки"
rl_done $fail
exit $fail
