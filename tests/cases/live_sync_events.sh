# The Live Sync event engine (service.sh ev_setup / ev_loop): busybox
# inotifyd writes "<events> TAB <dir> TAB <name>" lines into the FIFO the
# watcher reads with read -t. Here busybox is a fake whose inotifyd prints
# scripted events, lives a few seconds and exits; WATCH_RESTART_MAX ends
# the loop (poll mode takes over, which is not entered here). Waits are real
# seconds: read -t has no stub.

# ev_fake_busybox - $TUC_ROOT/busybox: inotifyd run n prints events.<n>
# and lives life.<n> seconds (default 2); with mkuser, run 1 first creates
# cacerts-added with a certificate, as Android does for the first one.
ev_fake_busybox() {
  cat >"$TUC_ROOT/busybox" <<'FAKE'
#!/bin/sh
[ "$1" = inotifyd ] || exit 1
n=$(cat "$TUC_ROOT/.ino_n" 2>/dev/null)
n=$((${n:-0} + 1))
echo "$n" >"$TUC_ROOT/.ino_n"
shift 2
echo "$*" >>"$TUC_ROOT/ino.args"
if [ "$n" = 1 ] && [ -f "$TUC_ROOT/mkuser" ]; then
  mkdir -p "$TUC_ROOT/data/misc/user/0/cacerts-added"
  cat "$TUC_ROOT/mkuser" >"$TUC_ROOT/data/misc/user/0/cacerts-added/49a507ae.0"
fi
[ -f "$TUC_ROOT/events.$n" ] && cat "$TUC_ROOT/events.$n"
/bin/sleep "$(cat "$TUC_ROOT/life.$n" 2>/dev/null || echo 2)"
FAKE
  "$TUC_REAL_CHMOD" 755 "$TUC_ROOT/busybox"
}

# ev_has_read_t - the test shell's read has -t (busybox ash, mksh, bash;
# dash has none, and the watcher never runs under it on a device).
ev_has_read_t() {
  sh -c 'printf "x\n" | { read -r -t 1 v && [ "$v" = x ]; }' 2>/dev/null
}

# ev_run <restart max> - ev_setup + ev_loop of the real service.sh.
ev_run() {
  sh -c '
    bb=$1 max=$2
    set -- --b64cmd
    . "$0" >/dev/null
    BUSYBOX=$bb
    _BB_APPLETS=inotifyd
    WATCH_DEBOUNCE=1 WATCH_TICK=1 WATCH_MAX_DELAY=5 WATCH_RESTART_MAX=$max
    ev_setup || exit 2
    ev_loop
    ev_stop_inotifyd
    exec 3>&-
    exit 0
  ' "$TUC_MOD/service.sh" "$TUC_ROOT/busybox" "$1"
}

ev_count() { grep -c -- "$1" "$TUC_LOG" 2>/dev/null || :; }

test_event_burst_becomes_one_sync() {
  ev_has_read_t || { echo "no read -t in this sh: not run"; return 0; }
  new_device 33
  run_mod post-fs-data.sh
  ev_fake_busybox
  user_cert test-ca.pem "$TEST_HASH.0"
  printf 'n\t%s\t%s\nw\t%s\t%s\n' "$TUC_USER" "$TEST_HASH.0" "$TUC_USER" "$TEST_HASH.0" >"$TUC_ROOT/events.1"
  echo 3 >"$TUC_ROOT/life.1"
  ev_run 0
  assert_eq "$(ev_count "Change detected (2 event(s), first: n cacerts-added/$TEST_HASH.0)")" 1 "one sync for the burst of two events"
  assert_eq "$(ev_count "Live sync started")" 1 "syncs"
  assert_file "$TUC_SYS/$TEST_HASH.0" "the new cert reached the store"
  assert_grep "switching to poll mode" "$TUC_LOG" "loop ended by the restart limit"
  assert_eq "$(cat "$TUC_ROOT/.ino_n")" 1 "inotifyd runs"
}

test_new_cacerts_added_restarts_inotifyd_on_it() {
  ev_has_read_t || { echo "no read -t in this sh: not run"; return 0; }
  new_device 33
  run_mod post-fs-data.sh
  ev_fake_busybox
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_ROOT/mkuser"
  printf 'n\t%s\t%s\n' "${TUC_USER%/*}" "cacerts-added" >"$TUC_ROOT/events.1"
  echo 3 >"$TUC_ROOT/life.1"
  echo 1 >"$TUC_ROOT/life.2"
  ev_run 0
  assert_grep "Watch targets changed - restarting inotifyd" "$TUC_LOG" "restart logged"
  assert_eq "$(cat "$TUC_ROOT/.ino_n")" 2 "inotifyd runs"
  assert_eq "$(sed -n 1p "$TUC_ROOT/ino.args" | grep -c "cacerts-added:" || :)" 0 "first run: no cacerts-added yet"
  assert_eq "$(sed -n 2p "$TUC_ROOT/ino.args" | grep -c "$TUC_USER:" || :)" 1 "second run watches cacerts-added"
  assert_eq "$(ev_count "Live sync started")" 1 "syncs"
  assert_file "$TUC_SYS/$TEST_HASH.0" "the first user cert reached the store"
}

test_overflow_and_a_dead_inotifyd_resync() {
  ev_has_read_t || { echo "no read -t in this sh: not run"; return 0; }
  new_device 33
  run_mod post-fs-data.sh
  ev_fake_busybox
  printf 'o\t\t\n' >"$TUC_ROOT/events.1"
  echo 1 >"$TUC_ROOT/life.1"
  echo 1 >"$TUC_ROOT/life.2"
  ev_run 1
  assert_eq "$(ev_count "Change detected (1 event(s), first: o /)")" 1 "overflow synced"
  assert_grep "is gone - restarting (1/1)" "$TUC_LOG" "dead inotifyd restarted"
  assert_eq "$(ev_count "inotifyd is running again - syncing")" 1 "resync after the restart"
  assert_eq "$(ev_count "Live sync started")" 2 "syncs"
  assert_grep "inotifyd failed 2 times within 600s - switching to poll mode" "$TUC_LOG" "then poll mode"
  assert_eq "$(cat "$TUC_ROOT/.ino_n")" 2 "inotifyd runs"
}
