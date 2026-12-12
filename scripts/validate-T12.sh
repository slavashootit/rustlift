#!/bin/zsh
# T12 validator: «Безпечно вийняти» — jobs, programs with open files, exFAT/NFD, other volumes, eject; T1–T16 still green.
# Live runs use ONLY disk images this script makes itself (hdiutil, in a temp folder): RUSTLIFT_EJECT_ONLY_IMAGES=1
# makes the core refuse every disk that is not an image, so KINGSTON, Seagate and the rest are never touched.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
export RUSTLIFT_EJECT_ONLY_IMAGES=1
export RUSTLIFT_TEST_DIR=$(mktemp -d -t rustlift-t12)
before=$(mount | grep -c '^/dev/')
cleanup() {
  # Detach any test image left behind (only images under our temp folder).
  hdiutil info | awk -v d="$RUSTLIFT_TEST_DIR" '/^image-path/{p=($3 ~ d)} p && /^\/dev\/disk[0-9]+[ \t]/{print $1}' | while read dev; do hdiutil detach -force -quiet "$dev"; done
  rm -rf "$RUSTLIFT_TEST_DIR"
}
trap cleanup EXIT

echo "== T11 (і T1–T16 всередині)"
./scripts/validate-T11.sh >"$RUSTLIFT_VLOG/t11.log" 2>&1 && ok "validate-T11" || { bad "validate-T11"; grep -a FAIL "$RUSTLIFT_VLOG/t11.log" | head -20; }

echo "== Виймання в ядрі (лише образи hdiutil)"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test eject 2>&1)
echo "$out" | grep -q "test result: ok. 6 passed" && ok "lsof (групування, «тримає 3 файли», термінал, служби, сам Rustlift, кирилиця як \\\\xD0), назви програм (зовнішній .app), 1 файл / 3 файли / 5 файлів, «dissented by PID», mount з пробілами, NFD з каталогу без ._ і правило exFAT; наживо: вільний APFS виймається, tail -f на exFAT названо й звичайне виймання відмовлено, примусове виходить, копіювання на образ видно й після зупинки виймається, два томи — «лише цей» і «всі», / відмовлено" || { bad "eject tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_eject_check rl_eject; do grep -q "char \*$f(" core/include/rlcore.h || bad "заголовок C: $f"; done
ok "заголовок C"
grep -q 'RUSTLIFT_EJECT_ONLY_IMAGES' core/src/eject.rs && grep -q 'Внутрішній диск Мака не виймається' core/src/eject.rs && ok "запобіжники: лише образи в тестах, внутрішній диск ніколи" || bad "запобіжники"
grep -q '/bin/sync' core/src/eject.rs && ok "sync перед вийманням" || bad "sync"

echo "== Через вікно без кліків (selftest на образах)"
st=$(RUSTLIFT_EJECT_SELFTEST=1 /Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest)
for k in "безпечне виймання: перевірка й виймання через міст" "безпечне виймання: хто тримає і примусово" \
         "безпечне виймання: чекає копіювання" "безпечне виймання: exFAT і назви NFD з каталогу"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done

echo "== Вікно"
for k in "Безпечно вийняти диск" '"e", \[.command\]' "disk.eject." "static func actions(volumes" "cassetteMenu" "func animateEject" \
         "T.reduceMotion" "accessibilityDisplayShouldReduceMotion" "Дочекатися й вийняти" "Зупинити й вийняти" "Спробувати ще" \
         "Вийняти примусово" "Полікувати назви" "Вийняти всі" "Rename.windowsFix" "в Домівку"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done
# The T9 queue is never touched by ejecting.
grep -q "pendingCancel" app/Eject.swift && [[ $(grep -c "pendingCancel" app/Eject.swift) -eq 1 ]] && ok "черга T9 не скасовується (лише прибирання selftest)" || bad "черга T9"

after=$(mount | grep -c '^/dev/')
[[ $after -le $before ]] && ok "тестових образів не лишилося" || bad "лишилися змонтовані образи"

echo
[[ $fail -eq 0 ]] && echo "T12: усе зелене" || echo "T12: є помилки"
rl_done $fail
exit $fail
