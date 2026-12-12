#!/bin/zsh
# T1 validator: Rust tests + clippy, app build, Swift→Rust selftest.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
step() { echo "\n== $1"; }
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

step "Rust: тести"
cargo test --quiet --manifest-path core/Cargo.toml 2>&1 | grep -E "test result|FAILED|panicked" ; [[ ${pipestatus[1]} -eq 0 ]] && ok "cargo test" || bad "cargo test"

step "Rust: clippy"
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy без зауважень" || bad "clippy"

step "Збірка застосунку"
./build.sh >/dev/null 2>&1 && [[ -x /Applications/Rustlift.app/Contents/MacOS/Rustlift ]] && ok "/Applications/Rustlift.app" || bad "build.sh"

step "Міст Swift → Rust"
/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest && ok "selftest" || bad "selftest"

step "Обов'язкове в коді"
for k in "rl_job_start" "rl_volumes_merge" "unique_path" "clonefile"; do grep -q "$k" core/src/*.rs && ok "$k" || bad "$k"; done
for k in "toggleQuickLook" "transferToOther(.copy)" "trashSelection" "func undo" "registerForDraggedTypes" "showHidden"; do grep -q "$k" app/*.swift && ok "$k" || bad "$k"; done

echo
[[ $fail -eq 0 ]] && echo "T1: усе зелене" || echo "T1: є помилки"
rl_done $fail
exit $fail
