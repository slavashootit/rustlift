#!/bin/zsh
# T16 validator: archives (compress, extract, look inside, passwords, split volumes, Windows names); T1–T14 still green.
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }

echo "== T14 (і T1–T9 всередині)"
./scripts/validate-T14.sh >"$RUSTLIFT_VLOG/t14.log" 2>&1 && ok "validate-T14" || { bad "validate-T14"; grep -a FAIL "$RUSTLIFT_VLOG/t14.log" | head -20; }

echo "== Інструменти"
for t in 7zz; do [[ -x /opt/homebrew/bin/$t || -x /usr/local/bin/$t ]] || bad "немає $t (brew install sevenzip)"; done
for t in /usr/bin/tar /usr/bin/ditto /usr/bin/iconv /usr/bin/gzip; do [[ -x $t ]] || bad "немає $t"; done
ok "інструменти на місці"

echo "== Архіви в ядрі"
out=$(cargo test --quiet --release --manifest-path core/Cargo.toml --test archive 2>&1)
echo "$out" | grep -q "test result: ok. 9 passed" && ok "назви й томи; zip з кирилицею (без .DS_Store/._*/__MACOSX, UTF-8, перегляд, (2), байт-у-байт); кілька файлів → своя тека, .gz → файл; Windows-zip CP866/CP1125/CP1251 (перегляд, розпакування, вибране, Quick Look); 7z і zip з паролем (need/wrong, пароля нема в аргументах); стиснення з паролем туди й назад; розбитий 7z з будь-якого тому й бракує тому; tar.gz (перегляд, усе, вибрана тека); 7z і скасування з прибиранням; оригінали не змінились" || { bad "archive tests"; echo "$out" | tail -30; }
cargo clippy --quiet --manifest-path core/Cargo.toml --all-targets -- -D warnings && ok "clippy" || bad "clippy"
for f in rl_archive_dir rl_archive_split rl_archive_kind rl_archive_extract rl_archive_compress rl_archive_default_name rl_archive_peek; do
  grep -q "$f" core/include/rlcore.h || bad "заголовок C: $f"
done
ok "заголовок C"
# A password never goes into 7zz's arguments: it is written to stdin (a bare "-p" only switches the prompt on).
grep -q 'write_all(pw.as_bytes())' core/src/archive.rs && ! grep -nE '"-p[^"]|format!\("-p' core/src/archive.rs && ok "пароль лише через stdin" || bad "пароль в аргументах 7zz"
grep -q 'fn is_ours' core/src/archive.rs && grep -q 'fn clean_junk' core/src/archive.rs && grep -q 'ancestors().any(is_ours)' core/src/archive.rs && ok "прибирання лише в наших .rlarc-" || bad "захист чужих файлів"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest)
echo "$st" | grep -q "OK   архіви: zip → перегляд → розпакування через міст" && ok "selftest: архіви через міст" || bad "selftest архіви"
echo "$st" | grep -q "OK   архіви: zip у панелі як тека, Quick Look, вгору" && ok "selftest: панель заходить в архів" || bad "selftest панель і архів"

echo "== Вікно"
for k in "Стиснути в zip" "Стиснути в 7z" "Розпакувати сюди" "Відкрити як теку" "Витягти поруч з архівом" "Витягти в іншу панель" \
         "NSSecureTextField" "static func actions(for urls" "archive.extract" "archive.zip" "func doubleClicked" "ArchiveDrag" \
         "NSFilePromiseProvider" "func previewURLs" "Archive.readOnly" "archive = 3"; do
  grep -rq -- "$k" app/ && ok "$k" || bad "$k"
done
! grep -rn "passwords\[" app/ | grep -E "UserDefaults|write|print\(" && ok "пароль ніде не пишеться (лише пам'ять)" || bad "пароль пишеться"

echo
[[ $fail -eq 0 ]] && echo "T16: усе зелене" || echo "T16: є помилки"
rl_done $fail
exit $fail
