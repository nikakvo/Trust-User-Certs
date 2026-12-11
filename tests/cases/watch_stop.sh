# --watch-stop and a watcher that ignores TERM: the hard kill takes the
# watcher's children too. They are looked up by parent pid, so that must
# happen while the watcher is still their parent.

# ws_alive <pid> - exists and is no zombie (a dead child of a shell that never
# waits stays a zombie). Waits below use the real sleep: the one on PATH is a
# stub that returns at once.
ws_alive() {
  _al=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  case "${_al##*) }" in Z* | X* | '') return 1 ;; esac
  return 0
}

test_stop_of_a_hung_watcher_kills_its_children() {
  new_device 33
  # A watcher of this module (its argv names service.sh) that ignores TERM
  # and has one child, started once and never again.
  sh -c 'trap "" TERM; tail -f /dev/null & echo "$!" >"$1.tmp"; mv "$1.tmp" "$1"; wait' \
    "$TUC_MOD/service.sh" "$TUC_ROOT/child.pid" </dev/null >/dev/null 2>&1 &
  watcher=$!
  _i=0
  while [ ! -s "$TUC_ROOT/child.pid" ] && [ "$_i" -lt 500 ]; do /bin/sleep 0.01; _i=$((_i + 1)); done
  child=$(cat "$TUC_ROOT/child.pid" 2>/dev/null)
  echo "$watcher" >"$TUC_DATA/watcher.pid"
  # No pkill: the /proc scan by parent pid runs and really signals.
  printf 'CMD_PKILL=\n' >"$TUC_ROOT/hooks.sh"
  out=$(run_mod service.sh --watch-stop)
  _i=0
  while [ -n "$child" ] && ws_alive "$child" && [ "$_i" -lt 100 ]; do /bin/sleep 0.01; _i=$((_i + 1)); done
  child_alive=0
  [ -n "$child" ] && ws_alive "$child" && child_alive=1
  [ -n "$child" ] && kill -9 "$child" 2>/dev/null
  kill -9 "$watcher" 2>/dev/null
  assert_eq "${child:+set}" set "precondition: the watcher's child started"
  assert_eq "$(echo "$out" | tr '\n' ' ')" "watcher=stopped rc=0 " "stop output"
  assert_grep "ignored TERM - killed" "$TUC_LOG" "hard kill logged"
  assert_eq "$child_alive" 0 "the watcher's child is gone"
  assert_no_file "$TUC_DATA/watcher.pid" "pid file cleared"
}
