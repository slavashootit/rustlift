#!/bin/zsh
# T29 validator: рух і прилад (пружини, ковзне виділення, вкладки, push, пошук, пілюля, утримання, скелет, смужка розміру);
# T28 (і T1–T27) still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T28 (і T1–T27, база не зламана)"
./scripts/validate-T28.sh >"$RUSTLIFT_VLOG/t28.log" 2>&1 && ok "validate-T28" || { bad "validate-T28"; tail -20 "$RUSTLIFT_VLOG/t28.log"; }

echo "== Ядро"
cargo test --quiet --manifest-path core/Cargo.toml --test settings 2>&1 | grep -q "test result: ok" && ok "налаштування: смужка розміру типово ввімкнена, старий файл читається" || bad "settings tests"

echo "== Рух у коді"
for k in "struct SpringSpec" "enum Motion" "final class MotionClock" "final class StretchBar" "final class HoldButton" "enum HoldConfirm" "final class SkeletonView" \
         "static func reveal" "static func ghostOut" "static func slideIn" "static func land" "func t29Selftest" "func syncGlide" "func placeTabPill" \
         "func showDropMarker" "func listBudgeted" "func flashDone" "static func digits" "size_bar" "springy = true"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done
# Every motion respects «Зменшити рух»: the shared entry points check Motion.on / T.reduceMotion, nothing animates around them.
grep -q "static var on: Bool { !T.reduceMotion }" app/Motion.swift && ok "Motion.on = !T.reduceMotion" || bad "Motion.on"
grep -rn "NSAnimationContext" app/ | grep -v "Sidebar.swift" | grep -q . && bad "нова анімація поза Motion (NSAnimationContext)" || ok "нові анімації лише через Motion"
# The dangerous actions ask by holding.
grep -q "HoldConfirm.ask" app/Trash.swift && ok "Смітник і «видалити назавжди» — утриманням" || bad "Trash hold"
grep -q "HoldConfirm.make" app/Eject.swift && ok "примусове виймання — утриманням" || bad "Eject hold"
grep -q "HoldConfirm.ask" app/Eject.swift && ok "«Забути диск» — утриманням" || bad "Forget hold"
grep -q "static func deleteSheet" app/Space.swift && ok "«Місце на дисках»: видалення з питанням" || bad "Space delete"
grep -q "Motion.reveal(panel" app/Palette.swift app/Nav.swift app/Search.swift && ok "⌘K, ⌘P, пошук розкриваються пружиною" || bad "panel reveal"

echo "== Вікно (selftest у зібраному застосунку)"
./build.sh >"$RUSTLIFT_VLOG/build29.log" 2>&1 && ok "build.sh" || { bad "build.sh"; tail -15 "$RUSTLIFT_VLOG/build29.log"; }
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest >"$RUSTLIFT_VLOG/self29.log" 2>&1
n=$(grep -c "^OK   T29" "$RUSTLIFT_VLOG/self29.log")
(( n >= 13 )) && ok "selftest T29: $n перевірок зелені" || bad "selftest T29: лише $n"
grep -q "^FAIL" "$RUSTLIFT_VLOG/self29.log" && { bad "selftest має FAIL"; grep "^FAIL" "$RUSTLIFT_VLOG/self29.log" | head; } || ok "selftest без FAIL"

echo
[[ $fail -eq 0 ]] && echo "T29: усе зелене" || echo "T29: є помилки"
rl_done $fail
exit $fail
