#!/bin/zsh
# T23 validator: the search conversation — MCP tools (rlmcp), new plan fields, instant follow-ups, Claude's answer,
# the window bridge; T1–T22 still green. Read-only on the user's catalogs; his settings and chats stay as they were.
# RUSTLIFT_LIVE_CLAUDE=0 skips the one live question to Claude (Haiku, subscription).
cd "${0:A:h}/.."
source scripts/lib/lock.sh && rl_lock
source "$HOME/.cargo/env" 2>/dev/null || true
fail=0
ok() { echo "OK   $1"; }
bad() { echo "FAIL $1"; fail=1; }
sup="$HOME/Library/Application Support/Rustlift"
sum() { [[ -f "$1" ]] && shasum "$1" | cut -d' ' -f1 || echo "нема"; }
typeset -A before
for f in settings.json projects.json history.json shelf.json chats.json; do before[$f]=$(sum "$sup/$f"); done
work=$(mktemp -d -t rustlift-t23)
trap 'rm -rf "$work"' EXIT INT TERM

if [[ -z "$RUSTLIFT_SKIP_CHAIN" ]]; then
  echo "== T22 (і T1–T21 всередині)"
  ./scripts/validate-T22.sh >"$RUSTLIFT_VLOG/t22.log" 2>&1 && ok "validate-T22" || { bad "validate-T22"; grep -a FAIL "$RUSTLIFT_VLOG/t22.log" | head -20; }
fi

echo "== Ядро: cargo test"
(cd core && cargo test --release --quiet --test agent >"$work/agent.log" 2>&1) && ok "cargo test --test agent (MCP, пошук, refine, відповідь Claude)" || { bad "cargo test --test agent"; tail -30 "$work/agent.log"; }
(cd core && cargo test --release --quiet --test assistant --test index --test project_filter >"$work/old.log" 2>&1) && ok "старі тести пошуку й помічника (T3, T4, T8)" || { bad "старі тести пошуку"; grep -a -E "panicked|FAILED" "$work/old.log" | head; }

echo "== rlmcp у застосунку"
mcp=/Applications/Rustlift.app/Contents/MacOS/rlmcp
[[ -x $mcp ]] && ok "rlmcp лежить у Rustlift.app" || bad "нема $mcp"
prompt=$($mcp --prompt 2>/dev/null)
for k in "Сьогодні" "search_files" "list_folder" "media_info" '"reply"' '"suggestions"' "Не більше 4 викликів"; do
  [[ $prompt == *"$k"* ]] && ok "промпт: $k" || bad "промпт без «$k»"
done
out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_files","arguments":{"text":"відео","limit":3}}}' | $mcp 2>/dev/null)
[[ $(print -r -- "$out" | wc -l | tr -d ' ') == 3 ]] && ok "MCP: три відповіді на три запити (сповіщення без відповіді)" || bad "MCP: відповідей $(print -r -- "$out" | wc -l)"
print -r -- "$out" | grep -q '"search_files"' && print -r -- "$out" | grep -q '"list_folder"' && print -r -- "$out" | grep -q '"media_info"' && ok "MCP: tools/list — три інструменти" || bad "MCP: tools/list"
print -r -- "$out" | grep -q 'Зрозумів:' && ok "MCP: search_files на справжніх каталогах" || bad "MCP: search_files"
t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_files","arguments":{"text":"відео за вересень","limit":30}}}' | $mcp >/dev/null 2>&1
t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
ms=$(perl -e "printf '%.0f', ($t1-$t0)*1000")
(( ms < 3000 )) && ok "MCP: запуск + каталоги + пошук за $ms мс" || bad "MCP повільний: $ms мс"

echo "== Вікно"
st=$(/Applications/Rustlift.app/Contents/MacOS/Rustlift --selftest 2>/dev/null)
for k in "розмова: миттєве уточнення через міст" "розмова: нове слово йде до Claude" "розмова: відповідь Claude → список" \
         "розмова: відповідь без JSON показується як є" "розмова: промпт знає диски й правила" "розмова: rlmcp поруч із застосунком" \
         "розмова: статус інструмента" "розмова: історія зберігається й читається" "колонки: пресет — лише для активної панелі"; do
  echo "$st" | grep -q "OK   $k" && ok "selftest: $k" || { bad "selftest: $k"; echo "$st" | grep "$k"; }
done
echo "$st" | grep -q "selftest: усе гаразд" && ok "selftest: усе інше теж" || { bad "selftest: є помилки"; echo "$st" | grep FAIL; }
for k in "final class ChatView" "func send(" "func typedInChat" "func acceptPreview" "--strict-mcp-config" '"--setting-sources", ""' \
         '"--tools", ""' "--system-prompt-file" "--resume" "mcp__rl__search_files" "ChatStore.save" "endConversation" "chats.json"; do
  grep -rqF -- "$k" app/ && ok "код: $k" || bad "код без «$k»"
done
for k in "func fitPanes" "func tabToOther" "autoHidden" "NSView.frameDidChangeNotification" "width: 720, height: 520" "p.tabs.count > 1 { p.closeTab() }" "NSApp.hide(nil)" "final class PassStack" "setVisibilityPriority" "setClippingResistancePriority(.defaultLow"; do
  grep -rqF -- "$k" app/ && ok "T23.1 код: $k" || bad "T23.1 код без «$k»"
done
grep -q 'cp core/target/release/rlmcp' build.sh && ok "build.sh кладе rlmcp у застосунок" || bad "build.sh без rlmcp"

echo "== Живий Claude (Haiku, підписка)"
cli=""
for c in "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude; do [[ -x $c ]] && { cli=$c; break; }; done
if [[ "$RUSTLIFT_LIVE_CLAUDE" == "0" || -z $cli ]]; then
  echo "SKIP живе питання (RUSTLIFT_LIVE_CLAUDE=0 або нема claude)"
else
  mkdir -p "$work/chat" && cd "$work/chat"
  print -r -- "{\"mcpServers\":{\"rl\":{\"command\":\"$mcp\",\"args\":[]}}}" > mcp.json
  print -r -- "$prompt" > prompt.txt
  t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  echo 'знайди відео за вересень, які найбільші?' | "$cli" -p --model haiku --strict-mcp-config --mcp-config mcp.json --setting-sources "" --tools "" \
    --allowedTools "mcp__rl__search_files,mcp__rl__list_folder,mcp__rl__media_info" --system-prompt-file prompt.txt \
    --output-format stream-json --verbose > out.jsonl 2>err.txt
  t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  cd - >/dev/null
  res=$(python3 -c "
import json,sys
tools=0; r=None
for l in open('$work/chat/out.jsonl'):
    try: d=json.loads(l)
    except Exception: continue
    if d.get('type')=='assistant':
        tools+=sum(1 for c in d['message']['content'] if c.get('type')=='tool_use')
    if d.get('type')=='result': r=d
if not r: print('none'); sys.exit()
txt=r.get('result','')
s=txt.find('{'); e=txt.rfind('}')
ok='yes'
try: j=json.loads(txt[s:e+1]); ok='yes' if 'reply' in j else 'no'
except Exception: ok='no'
print(f\"{tools} {ok} {r.get('total_cost_usd',0):.4f} {r.get('is_error')}\")
")
  secs=$(perl -e "printf '%.1f', $t1-$t0")
  if [[ $res == none ]] || grep -qi -E "login|authenticat" "$work/chat/err.txt"; then
    echo "SKIP живе питання: claude не відповів (не залогінений?) — $(head -c 200 "$work/chat/err.txt")"
  else
    read tools structured cost iserr <<< "$res"
    (( tools >= 1 )) && ok "Claude сам викликав інструменти: $tools" || bad "Claude не викликав search_files"
    [[ $structured == yes ]] && ok "відповідь — JSON з reply" || echo "WARN відповідь не JSON (вікно покаже текст як є)"
    echo "INFO живе питання: $secs с, \$$cost еквівалента (за підпискою — лише ліміт)"
  fi
fi

echo "== Файли користувача"
for f in settings.json projects.json shelf.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || bad "$f змінено"
done
# History and chats change when the user uses Rustlift while the validator runs: tests never write them.
for f in history.json chats.json; do
  [[ $(sum "$sup/$f") == "${before[$f]}" ]] && ok "справжній $f не змінено" || echo "WARN $f змінився (мабуть, ти користувався Rustlift під час прогону; тести його не пишуть)"
done

echo
[[ $fail -eq 0 ]] && echo "T23: усе зелене" || echo "T23: є помилки"
rl_done $fail
exit $fail
