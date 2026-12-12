#!/bin/zsh
# T8 validator: project filter (#проєкт in search, project names in the assistant); T1–T7 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T7 (і T1–T6 всередині)"
./scripts/validate-T7.sh >"$RUSTLIFT_VLOG/t7.log" 2>&1 && ok "validate-T7" || { bad "validate-T7"; grep -a FAIL "$RUSTLIFT_VLOG/t7.log" "$RUSTLIFT_VLOG/t6.log" "$RUSTLIFT_VLOG/t5.log" | head -20; }

echo "== Фільтр проєкту в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test project_filter 2>&1)
echo "$out" | grep -q "test result: ok" && ok "# з помилкою й розкладкою, відмінки, кілька проєктів, без теки медіа, відключений диск, невідомий #, «для стану», старий план" || { bad "project_filter tests"; echo "$out" | tail -30; }
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml 2>&1)
echo "$out" | grep -q "FAILED\|panicked" && { bad "усі тести ядра"; echo "$out" | grep -B2 -A10 "panicked" | head -30; } || ok "усі тести ядра"
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
grep -q "rl_projects_suggest" core/include/rlcore.h && ok "заголовок C" || bad "заголовок C"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   проєкт: фільтр через міст" >/dev/null && ok "selftest: фільтр проєкту" || bad "selftest фільтра проєкту"

echo "== Приклад на справжніх каталогах (лише читання)"
# Needs a project from your own index: RL_LIVE_PROJECT="Назва" scripts/validate-T8.sh. Unset → skipped.
if [[ -n "${RL_LIVE_PROJECT:-}" ]]; then
  ex=$(cargo run --quiet --release --manifest-path core/Cargo.toml --example q -- "#${RL_LIVE_PROJECT} pdf" 2>&1)
  echo "$ex" | grep -qi "Проєкт: ${RL_LIVE_PROJECT}" && ok "q «#${RL_LIVE_PROJECT} pdf»: плашка проєкту" || { bad "q «#${RL_LIVE_PROJECT} pdf»"; echo "$ex" | head -20; }
  hits=$(echo "$ex" | grep "^    " )
  [[ -n "$hits" ]] && ! echo "$hits" | grep -vqi "${RL_LIVE_PROJECT}" && ok "q: усі результати з тек проєкту" || { echo "$ex" | head -20; bad "q: результати не з тек проєкту"; }
else
  echo "  (пропущено: задай RL_LIVE_PROJECT, щоб перевірити на своїх каталогах)"
fi

echo "== Вікно"
for k in "class ProjectSuggest" "Core.projectsSuggest" "rl_projects_source" "var projects: \[String\]" "Проєкти (поле \"projects\")" "func dropProject" "excluded.insert" "insertTab"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done

echo
[[ $fail -eq 0 ]] && echo "T8: усе зелене" || echo "T8: є помилки"
rl_done $fail
exit $fail
