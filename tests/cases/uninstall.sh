# uninstall.sh: stops only the module's own watcher and inotifyd (a PID file
# is never trusted alone), unmounts an overlay still there and removes the
# data dir. run_uninstall is in staging_mount.sh. The processes are this
# test's own children; their argv stands in for the real ones.

# un_child <argv0> [args] - a child that lives until it is killed; prints its pid.
un_child() {
  sh -c 'while :; do /bin/sleep 1; done' "$@" </dev/null >/dev/null 2>&1 &
  echo $!
}

# un_named <pid> <text> - waits up to ~5 s until the child's argv holds
# <text> (between fork and exec it still shows the parent's).
un_named() {
  _i=0
  until grep -q -F -- "$2" "/proc/$1/cmdline" 2>/dev/null || [ "$_i" -ge 50 ]; do /bin/sleep 0.1; _i=$((_i + 1)); done
}

# un_alive <pid> - exists and is not a zombie.
un_alive() {
  _s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  _s=${_s##*) }
  case "$_s" in Z* | X* | '') return 1 ;; esac
  return 0
}

# un_gone <pid> - dead within ~5 s.
un_gone() {
  _i=0
  while un_alive "$1" && [ "$_i" -lt 50 ]; do /bin/sleep 0.1; _i=$((_i + 1)); done
  ! un_alive "$1"
}

test_uninstall_stops_the_watcher_and_its_inotifyd() {
  new_device 34
  w=$(un_child "$TUC_MOD/service.sh" --watch)
  i=$(un_child inotifyd - "$TUC_ROOT/data/misc/user/0:nydm")
  echo "$w" >"$TUC_DATA/watcher.pid"
  echo "$i" >"$TUC_DATA/inotifyd.pid"
  un_named "$w" "trust-user-certs/service.sh"
  un_named "$i" "inotifyd"
  run_uninstall
  un_gone "$w" || fail "watcher still running"
  un_gone "$i" || fail "inotifyd still running"
  kill -9 "$w" "$i" 2>/dev/null
  wait "$w" "$i" 2>/dev/null
}

test_uninstall_leaves_processes_that_are_not_ours() {
  new_device 34
  a=$(un_child other-module/service.sh --watch)
  b=$(un_child inotifyd - /elsewhere:nydm)
  echo "$a" >"$TUC_DATA/watcher.pid"
  echo "$b" >"$TUC_DATA/inotifyd.pid"
  un_named "$a" "other-module/service.sh"
  un_named "$b" "inotifyd"
  run_uninstall
  /bin/sleep 0.3
  un_alive "$a" || fail "a process named in watcher.pid but not ours was signalled"
  un_alive "$b" || fail "an inotifyd that is not ours was signalled"
  kill -9 "$a" "$b" 2>/dev/null
  wait "$a" "$b" 2>/dev/null
}

test_uninstall_unmounts_the_overlay_and_removes_the_data() {
  for sdk in 33 34; do
    new_device "$sdk"
    user_cert test-ca.pem "$TEST_HASH.0"
    run_mod post-fs-data.sh
    run_mod service.sh
    if [ "$sdk" -ge 34 ]; then store=$TUC_APEX; else store=$TUC_SYS; fi
    assert_grep " $store " "$TUC_MOUNTS" "SDK $sdk: precondition: overlay mounted"
    run_uninstall
    assert_no_grep " $store " "$TUC_MOUNTS" "SDK $sdk: overlay left mounted"
    assert_no_file "$store/$TEST_HASH.0" "SDK $sdk: user cert still in the store"
    assert_file "$store/0000000a.0" "SDK $sdk: stock store back"
    assert_no_file "$TUC_DATA" "SDK $sdk: data dir left"
  done
}

# The pre-v3 drop-in dir is the user's (never imported, only reported): an
# uninstall leaves it and its files alone.
test_uninstall_keeps_the_pre_v3_cert_dir() {
  new_device 34
  mkdir -p "$TUC_ROOT/data/local/tmp/cert"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_ROOT/data/local/tmp/cert/$TEST_HASH.0"
  run_uninstall
  assert_file "$TUC_ROOT/data/local/tmp/cert/$TEST_HASH.0" "a file in /data/local/tmp/cert deleted"
  assert_no_file "$TUC_DATA" "data dir left"
}
