# Locks: an owner counts only while it is a live process of this module; a
# lock whose holder died before writing its pid is reclaimed; reclaiming
# leaves nothing behind.

test_lock_without_owner_is_reclaimed() {
  new_device 33
  mkdir -p "$TUC_DATA/locks/stats.lock"
  in_mod 'write_stats X=1'
  assert_eq "$(stat_of X)" 1 "stats written past an ownerless lock"
  assert_eq "$(ls "$TUC_DATA/locks")" "" "nothing left in the lock dir"
}

test_lock_with_owner_is_not_taken() {
  new_device 33
  # A live process of this module: its argv names the module dir.
  tail -f /dev/null "$TUC_MOD/module.prop" >/dev/null 2>&1 &
  owner=$!
  mkdir -p "$TUC_DATA/locks/stats.lock"
  echo "$owner" >"$TUC_DATA/locks/stats.lock/pid"
  in_mod 'write_stats X=1'
  got=$(stat_of X)
  kept=$(cat "$TUC_DATA/locks/stats.lock/pid" 2>/dev/null)
  kill "$owner" 2>/dev/null
  assert_eq "$got" "" "stats written past a live owner"
  assert_eq "$kept" "$owner" "owner kept"
}

test_lock_of_a_recycled_pid_is_taken() {
  new_device 33
  # A live process that is not this module, holding a pid from an old lock.
  tail -f /dev/null >/dev/null 2>&1 &
  other=$!
  mkdir -p "$TUC_DATA/locks/stats.lock"
  echo "$other" >"$TUC_DATA/locks/stats.lock/pid"
  in_mod 'write_stats X=1'
  got=$(stat_of X)
  kill "$other" 2>/dev/null
  assert_eq "$got" 1 "stats written past a recycled pid"
  assert_eq "$(ls "$TUC_DATA/locks")" "" "nothing left in the lock dir"
}

# An inject ended by a reboot between writing and removing its namespace
# result file (ns_bind.<pid>, ns_unmount.<pid>) leaves it in the lock dir;
# the next boot clears it with the locks.
test_boot_clears_namespace_result_files() {
  new_device 34
  mkdir -p "$TUC_DATA/locks"
  printf '1 0\n' >"$TUC_DATA/locks/ns_bind.4321"
  printf '1 0\n' >"$TUC_DATA/locks/ns_unmount.4321"
  run_mod post-fs-data.sh
  assert_eq "$(ls "$TUC_DATA/locks")" "" "result files left in the lock dir"
}

# The watcher drops a dead owner's sync lock when it starts. A sync that takes
# the lock right after that keeps it: the watcher never deletes a lock it did
# not find stale.
test_watcher_start_keeps_a_lock_taken_after_the_stale_one() {
  new_device 33
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  mkdir -p "$TUC_DATA/locks/sync.lock"
  echo "$dead" >"$TUC_DATA/locks/sync.lock/pid"
  sh -c '
    out=$1
    set -- --b64cmd
    . "$0" >/dev/null
    daemon_detach() { :; }
    ev_setup() { return 1; }
    poll_loop() { cat "$SYNC_LOCK/pid" >"$out" 2>/dev/null; exit 0; }
    # Another sync of this module (here: this shell, its argv names the
    # module) takes the lock the moment the stale one is gone.
    _lock_drop() {
      mv "$1" "$1.gone" && rm -rf "$1.gone" || return 1
      mkdir "$1" && echo "$$" >"$1/pid"
      echo "$$" >"$out.taker"
    }
    run_watcher
  ' "$TUC_MOD/service.sh" "$TUC_ROOT/lock.after"
  assert_file "$TUC_ROOT/lock.after.taker" "precondition: stale lock dropped and taken"
  assert_eq "$(cat "$TUC_ROOT/lock.after" 2>/dev/null)" "$(cat "$TUC_ROOT/lock.after.taker" 2>/dev/null)" "lock of the sync that took it"
}

test_two_watcher_starts_at_once_leave_one_watcher() {
  new_device 33
  cat >"$TUC_ROOT/hooks.sh" <<'H'
# Poll mode: no inotifyd is started.
BUSYBOX=
# The first starter, between its check and its pid file write, lets a
# second one run from start to end.
daemon_detach() {
  [ -e "$R/second" ] && return 0
  : >"$R/second"
  sh "$MODDIR/service.sh" --watch
  cat "$WATCH_PID_FILE" >"$R/pid.after.second" 2>/dev/null
  return 0
}
# A watcher that reached its loop; a third start then finds it running.
write_stats() {
  case "$1" in
    LIVESYNC_MODE=*)
      echo "$$" >>"$R/loops"
      ls "$LOCK_DIR" >"$R/locks.in.loop" 2>/dev/null
      if [ ! -e "$R/third" ]; then
        : >"$R/third"
        sh "$MODDIR/service.sh" --watch
        ls "$LOCK_DIR" >"$R/locks.after.third" 2>/dev/null
      fi
      exit 0
      ;;
  esac
  return 0
}
H
  run_mod service.sh --watch
  assert_eq "$(wc -l <"$TUC_ROOT/loops")" 1 "one watcher reached its loop"
  assert_eq "$(cat "$TUC_ROOT/pid.after.second" 2>/dev/null)" "" "the second starter wrote no pid file"
  assert_eq "$(cat "$TUC_DATA/watcher.pid" 2>/dev/null)" "$(cat "$TUC_ROOT/loops")" "pid file names the watcher"
  assert_eq "$(grep -c watch "$TUC_ROOT/locks.in.loop")" 0 "no watch lock while the watcher runs"
  assert_eq "$(grep -c watch "$TUC_ROOT/locks.after.third")" 0 "no watch lock after the already-running return"
}

# --watch-stop, right after its watcher.pid read (no watcher yet), lets a start
# run to its loop; the stop then goes on. The watcher must stay findable.
test_stop_racing_a_start_leaves_no_hidden_watcher() {
  new_device 33
  cat >"$TUC_ROOT/hooks.sh" <<'H'
BUSYBOX=
pid_is() {
  if [ "${TUC_ROLE:-}" = stop ] && [ ! -e "$R/started" ]; then
    : >"$R/started"
    TUC_ROLE=start sh "$MODDIR/service.sh" --watch
  fi
  pid_alive "$1" || return 1
  grep -q -F -- "$2" "/proc/$1/cmdline" 2>/dev/null
}
write_stats() {
  case "$1" in
    LIVESYNC_MODE=*)
      echo "$$" >>"$R/loops"
      exit 0
      ;;
  esac
  return 0
}
H
  out=$(TUC_ROLE=stop run_mod service.sh --watch-stop)
  assert_file "$TUC_ROOT/started" "precondition: a start ran during the stop"
  if [ -s "$TUC_ROOT/loops" ]; then
    assert_eq "$(cat "$TUC_DATA/watcher.pid" 2>/dev/null)" "$(cat "$TUC_ROOT/loops")" "pid file names the watcher that started"
  fi
  assert_eq "$(echo "$out" | grep -c '^rc=0$')" 1 "stop rc"
  assert_eq "$(ls "$TUC_DATA/locks" | grep -c watch)" 0 "no watch lock left"
}

# A stop that cannot take the watch lock from a live holder kills and clears
# nothing and says so.
test_stop_with_the_start_lock_held_reports_failure() {
  new_device 33
  mkdir -p "$TUC_DATA/locks/watch.lock"
  echo 1 >"$TUC_DATA/locks/watch.lock/pid"
  echo 1 >"$TUC_DATA/watcher.pid"
  printf 'lock_owner_alive() { return 0; }\n' >"$TUC_ROOT/hooks.sh"
  out=$(run_mod service.sh --watch-stop)
  assert_eq "$(echo "$out" | tr '\n' ' ')" "watcher=failed rc=1 " "stop output"
  assert_eq "$(cat "$TUC_DATA/watcher.pid" 2>/dev/null)" 1 "pid file kept"
  assert_eq "$(cat "$TUC_DATA/locks/watch.lock/pid" 2>/dev/null)" 1 "holder's lock kept"
}

# Turning Live Sync off with a stop that fails leaves the config on: the
# watcher still runs, and the switch and later boots must say so.
test_failed_stop_keeps_live_sync_on_in_the_config() {
  new_device 33
  mkdir -p "$TUC_DATA/locks/watch.lock"
  echo 1 >"$TUC_DATA/locks/watch.lock/pid"
  echo LIVE_SYNC=1 >"$TUC_DATA/config"
  printf 'lock_owner_alive() { return 0; }\n' >"$TUC_ROOT/hooks.sh"
  out=$(run_mod service.sh --config LIVE_SYNC 0)
  rc=$?
  assert_eq "$(echo "$out" | tr '\n' ' ')" "watcher=failed rc=1 " "config output"
  assert_eq "$rc" 1 "exit code"
  assert_eq "$(sed -n 's/^LIVE_SYNC=//p' "$TUC_DATA/config")" 1 "LIVE_SYNC kept on"
}
