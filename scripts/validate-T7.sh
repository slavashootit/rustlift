#!/bin/zsh
# T7 validator: duplicates across every disk; T1–T6 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T6 (і T1–T5 всередині)"
./scripts/validate-T6.sh >"$RUSTLIFT_VLOG/t6.log" 2>&1 && ok "validate-T6" || { bad "validate-T6"; grep -a FAIL "$RUSTLIFT_VLOG/t6.log" "$RUSTLIFT_VLOG/t5.log" "$RUSTLIFT_VLOG/t4.log" | head -20; }

echo "== Дублікати в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test dupes 2>&1)
echo "$out" | grep -q "test result: ok" && ok "копії, різний зміст, різний кінець, різна середина, поріг, відключений диск, кеш, зупинка, що лишити, xxHash64" || { bad "dupes tests"; echo "$out" | tail -25; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
grep -q "rl_dupes_start" core/include/rlcore.h && ok "заголовок C" || bad "заголовок C"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null | grep -a "OK   дублікати" >/dev/null && ok "selftest: міст дублікатів" || bad "selftest дублікатів"

echo "== Вікно"
for k in "class DupesWindow" "Core.dupesStart" "Core.dupesCancel" "trashItem(at:" "beginSheetModal" "Одна точна копія" "у шухляді" "ймовірно" "func tickable" "app?.reveal(" '"d", [.command, .option]' "toolsSection()" "onTool?(\"dupes\")"; do
  grep -rqF -- "$k" app/ && ok "$k" || bad "$k"
done
# Nothing is ticked by default: `marked` starts empty and is filled only by toggleCopy.
grep -q 'private var marked: Set<String> = \[\]' app/Dupes.swift && ! grep -n "marked = Set(" app/Dupes.swift >/dev/null && ok "типово нічого не відмічено" || bad "типово нічого не відмічено"
# Only Finder's Trash, never a hard delete.
! grep -nE "removeItem|unlink|remove_file" app/Dupes.swift core/src/dupes.rs >/dev/null && ok "лише Кошик, без видалення" || bad "у дублікатах є пряме видалення"

echo
[[ $fail -eq 0 ]] && echo "T7: усе зелене" || echo "T7: є помилки"
rl_done $fail
exit $fail
