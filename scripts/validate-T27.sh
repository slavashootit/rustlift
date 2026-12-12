#!/bin/zsh
# T27 validator: статус зверху (пілюля в тулбарі, черга) — T26 (і T1–T25) still green, wiring present.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T26 (і T1–T25, база не зламана)"
./scripts/validate-T26.sh >"$RUSTLIFT_VLOG/t26.log" 2>&1 && ok "validate-T26" || { bad "validate-T26"; tail -20 "$RUSTLIFT_VLOG/t26.log"; }

echo "== Статус зверху"
for k in "final class ActivityPill" "final class StatusLabel" "final class ActivityPanel" "func refreshActivity" "externalProgress" "func logActivity" "toggleActivity"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done
sed -n '/private func buildStatus/,/^    }/p' app/App.swift | grep -q "statusJob" && bad "рядок стану внизу ще містить статус завдань" || ok "рядок стану внизу без статусу завдань"
grep -qF 'Convert.plural(Int(s.done_files))), ' app/App.swift && ok "«1 файл / 2 файли / 5 файлів» у підсумку" || bad "відмінок у підсумку копіювання"

echo
[[ $fail -eq 0 ]] && echo "T27: усе зелене" || echo "T27: є помилки"
rl_done $fail
exit $fail
