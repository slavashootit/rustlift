# One validator chain or build at a time (sourced by every validate-T*.sh and build.sh).
#
# Why: all runs share /Applications/Rustlift.app (build.sh kills and replaces it) and used to share fixed log names
# in /tmp. Two chains at once (the main chat accepting a package while another chat validates) made a selftest run
# while the app was being rebuilt, or two scripts write the same log (holes of NUL bytes → «Binary file matches»).
# The outermost script takes the lock; nested ones see RUSTLIFT_LOCK_HELD and go straight on. Logs of nested
# validators go to a per-run folder (RUSTLIFT_VLOG), never to shared names.

rl_lock() {
  if [[ -z "$RUSTLIFT_LOCK_HELD" ]]; then
    local d=/tmp/rustlift-validate.lock waited=0 owner
    until mkdir "$d" 2>/dev/null; do
      owner=$(cat "$d/pid" 2>/dev/null)
      # The owner died without cleaning up (killed, crashed): take its lock over.
      if [[ -n "$owner" ]] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$d"; continue; fi
      # A lock folder without a pid for more than 10 s is half-made by a dead script.
      if [[ -z "$owner" && $waited -ge 10 ]]; then rm -rf "$d"; continue; fi
      (( waited == 0 )) && echo "… чекаю: зараз іде інший прогін валідатора чи збірки (pid ${owner:-?})" >&2
      sleep 1; waited=$((waited + 1))
      if (( waited > 3600 )); then echo "FAIL не дочекався замка $d (pid $owner)"; exit 1; fi
    done
    echo $$ > "$d/pid"
    export RUSTLIFT_LOCK_HELD=$$
    # Whoever makes the mess cleans it: tests write into $TMPDIR (Rust temp_dir()), so the whole chain gets its
    # own temp folder, removed when the outermost script exits — pass or fail. We hold the lock, so run folders
    # left by killed chains are dead and go too.
    local base=${$(getconf DARWIN_USER_TEMP_DIR)%/}
    rm -rf "$base"/rustlift-run.*(N)
    RUSTLIFT_RUN_TMP=$(mktemp -d "$base/rustlift-run.XXXXXX") && export TMPDIR="$RUSTLIFT_RUN_TMP/"
    # Released when this shell exits normally; a killed owner is detected by the pid check above.
    zshexit() {
      [[ "$RUSTLIFT_LOCK_HELD" == "$$" ]] || return 0
      [[ -n "$RUSTLIFT_RUN_TMP" ]] && rm -rf "$RUSTLIFT_RUN_TMP"
      rm -rf /tmp/rustlift-validate.lock
    }
  fi
  if [[ -z "$RUSTLIFT_VLOG" ]]; then
    export RUSTLIFT_VLOG=$(mktemp -d -t rustlift-vlog)
    RUSTLIFT_VLOG_OWNER=$$
  fi
}

# Call at the end of a validator: the outermost one says where the nested logs are when something failed.
rl_done() {
  [[ "$RUSTLIFT_VLOG_OWNER" == "$$" && "$1" -ne 0 ]] && echo "журнали вкладених валідаторів: $RUSTLIFT_VLOG"
  return 0
}
