# The audit findings fixed in v5.6: a change no watcher saw, Android's empty
# marks, gaps in the certificate numbers, a relative start path, log level 0
# and blanks in file names.

v56_st() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

v56_boot() {
  run_mod post-fs-data.sh
  run_mod service.sh >/dev/null
}

# v56_watch <events|poll> - run_watcher up to its first idle wait: the poll
# engine for real, or the event engine with a fake inotifyd that says nothing.
v56_watch() {
  sh -c '
    mode=$1
    set -- --b64cmd
    . "$0" >/dev/null
    daemon_detach() { :; }
    n=0
    wait() { n=$((n + 1)); [ "$n" -gt 2 ] && exit 0; return 0; }
    if [ "$mode" = poll ]; then
      ev_setup() { return 1; }
    else
      BUSYBOX="$TUC_ROOT/busybox" _BB_APPLETS=inotifyd
      WATCH_DEBOUNCE=1 WATCH_TICK=1 WATCH_RESTART_MAX=0
    fi
    run_watcher
  ' "$TUC_MOD/service.sh" "$1"
}

test_watcher_start_syncs_a_missed_add_poll() {
  new_device 34
  v56_boot
  user_cert test-ca.pem "$TEST_HASH.0"
  v56_watch poll
  assert_file "$TUC_APEX/$TEST_HASH.0" "cert added before the watcher start"
  assert_eq "$(stat_of LIVESYNCS)" 1 "syncs"
}

test_watcher_start_syncs_a_missed_removal_poll() {
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  v56_boot
  assert_file "$TUC_APEX/$TEST_HASH.0" "cert injected at boot"
  rm -f "$TUC_USER/$TEST_HASH.0"
  v56_watch poll
  assert_no_file "$TUC_APEX/$TEST_HASH.0" "cert removed before the watcher start"
}

test_watcher_start_syncs_a_missed_removal_events() {
  ev_has_read_t || { echo "no read -t in this sh: not run"; return 0; }
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  v56_boot
  rm -f "$TUC_USER/$TEST_HASH.0"
  ev_fake_busybox
  echo 4 >"$TUC_ROOT/life.1"
  v56_watch events
  assert_no_file "$TUC_APEX/$TEST_HASH.0" "cert removed before the watcher start"
  assert_eq "$(stat_of LIVESYNCS)" 1 "syncs"
  assert_grep "Certificates changed while Live Sync was not running" "$TUC_LOG" "reason logged"
  assert_no_grep "0 event(s)" "$TUC_LOG" "no event count without an event"
}

test_watcher_start_without_a_change_does_not_sync() {
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  v56_boot
  v56_watch poll
  assert_eq "$(stat_of LIVESYNCS)" "" "syncs"
}

test_watcher_start_after_a_sync_does_not_sync_again() {
  new_device 34
  v56_boot
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod service.sh --sync >/dev/null
  v56_watch poll
  assert_eq "$(stat_of LIVESYNCS)" 1 "syncs"
}

test_watcher_start_never_mounts_an_overlay() {
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  mkdir -p "$TUC_DATA/locks"
  v56_watch poll
  assert_no_grep "^mount " "$TUC_CALLS" "nothing mounted"
  assert_eq "$(stat_of LIVESYNCS)" "" "syncs"
}

test_watcher_start_does_not_sync_while_blocked() {
  new_device 34
  v56_boot
  user_cert test-ca.pem "$TEST_HASH.0"
  echo 3 >"$TUC_DATA/blocked"
  v56_watch poll
  assert_no_file "$TUC_APEX/$TEST_HASH.0" "guard active"
}

test_failed_sync_leaves_no_sync_state() {
  new_device 34
  v56_boot
  assert_file "$TUC_DATA/last_sync_state" "state after a good inject"
  user_cert test-ca.pem "$TEST_HASH.0"
  TUC_CP_FAIL_DEST=cacerts TUC_CP_FAIL_MODE=empty
  export TUC_CP_FAIL_DEST TUC_CP_FAIL_MODE
  run_mod service.sh --sync >/dev/null
  unset TUC_CP_FAIL_DEST TUC_CP_FAIL_MODE
  assert_no_file "$TUC_DATA/last_sync_state" "state after a failed sync"
  v56_watch poll
  assert_file "$TUC_APEX/$TEST_HASH.0" "synced at the next watcher start"
}

test_empty_mark_is_no_certificate() {
  for sdk in 33 34; do
    new_device "$sdk"
    user_cert test-ca.pem "$TEST_HASH.1"
    : >"$TUC_USER/$TEST_HASH.0"
    v56_boot
    if [ "$sdk" = 34 ]; then store=$TUC_APEX; else store=$TUC_SYS; fi
    st=$(run_mod service.sh --status)
    assert_eq "$(v56_st "$st" USER_CERTS)" 1 "USER_CERTS"
    assert_eq "$(v56_st "$st" USER_TRUSTED)" 1 "USER_TRUSTED"
    assert_eq "$(v56_st "$st" STORE_CERTS)" 4 "STORE_CERTS"
    assert_eq "$(v56_st "$st" INJECT_OK)" 1 "INJECT_OK"
    assert_eq "$(run_mod service.sh --certs | cut -d'|' -f1-3)" "$TEST_HASH.1|user|1" "--certs"
    # Android must still get from .0 to .1
    assert_file "$store/$TEST_HASH.0" "mark in the store"
  done
}

test_empty_mark_keeps_the_stock_certificate() {
  for awk in 1 0; do
    new_device 34
    [ "$awk" = 1 ] || echo 'CMD_AWK=""' >"$TUC_ROOT/hooks.sh"
    printf 'stock\n' >"$TUC_APEX/$TEST_HASH.0"
    user_cert test-ca.pem "$TEST_HASH.1"
    : >"$TUC_USER/$TEST_HASH.0"
    v56_boot
    assert_eq "$(cat "$TUC_APEX/$TEST_HASH.0")" stock "stock certificate (awk=$awk)"
    assert_file "$TUC_APEX/$TEST_HASH.1" "user certificate (awk=$awk)"
    assert_eq "$(stat_of INJECT_OK)" 1 "INJECT_OK (awk=$awk)"
  done
}

test_removed_certificate_becomes_a_mark_by_sync() {
  new_device 34
  printf 'stock\n' >"$TUC_APEX/$TEST_HASH.0"
  user_cert test-ca.pem "$TEST_HASH.0"
  user_cert test-ca.pem "$TEST_HASH.1"
  v56_boot
  : >"$TUC_USER/$TEST_HASH.0"
  out=$(run_mod service.sh --sync)
  assert_eq "$out" "rc=0" "sync"
  assert_eq "$(cat "$TUC_APEX/$TEST_HASH.0")" stock "stock certificate is back"
}

test_excluded_custom_over_a_mark_restores_the_stock() {
  new_device 34
  printf 'stock\n' >"$TUC_APEX/$TEST_HASH.0"
  mkdir -p "$TUC_DATA/certs" "$TUC_USER"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  : >"$TUC_USER/$TEST_HASH.0"
  echo 'TUC Test Root CA' >"$TUC_DATA/exclude_subjects"
  v56_boot
  assert_eq "$(cat "$TUC_APEX/$TEST_HASH.0")" stock "stock certificate"
}

test_number_gap_is_a_wrong_name() {
  new_device 34
  mkdir -p "$TUC_DATA/certs"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.1"
  v56_boot
  st=$(run_mod service.sh --status)
  assert_eq "$(v56_st "$st" CUSTOM_TRUSTED)" 0 "CUSTOM_TRUSTED"
  assert_eq "$(v56_st "$st" CUSTOM_BADNAME)" 1 "CUSTOM_BADNAME"
  assert_eq "$(run_mod service.sh --certs | cut -d'|' -f1-3)" "$TEST_HASH.1|custom|g0" "--certs"
  assert_grep "never reaches - rename it to $TEST_HASH.0" "$TUC_LOG" "hint in the log"
}

test_numbers_without_a_gap_are_fine() {
  new_device 34
  mkdir -p "$TUC_DATA/certs"
  i=0
  while [ "$i" -le 10 ]; do
    cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.$i"
    i=$((i + 1))
  done
  v56_boot
  st=$(run_mod service.sh --status)
  assert_eq "$(v56_st "$st" CUSTOM_TRUSTED)" 11 "CUSTOM_TRUSTED"
  assert_no_grep "never reaches" "$TUC_LOG" "no hint"
}

test_number_with_a_leading_zero_is_a_gap() {
  new_device 34
  mkdir -p "$TUC_DATA/certs"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.01"
  v56_boot
  assert_eq "$(run_mod service.sh --certs | cut -d'|' -f1-3 | tail -n 1)" "$TEST_HASH.01|custom|g1" "--certs"
}

test_action_names_the_number_a_gap_needs() {
  new_device 34
  cp "$TUC_REPO/action.sh" "$TUC_MOD/"
  mkdir -p "$TUC_DATA/certs"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.2"
  v56_boot
  run_mod action.sh >"$TUC_ROOT/out"
  assert_grep "custom $TEST_HASH.2: rename it to $TEST_HASH.0" "$TUC_ROOT/out" "action output"
}

# The process itself must show the module path, not only MODDIR.
test_relative_start_gets_the_full_path() {
  new_device 34
  v56_boot
  printf '%s\n' 'tr "\0" " " <"/proc/$$/cmdline" >"$R/cmdline"' >"$TUC_ROOT/hooks.sh"
  for how in ./service.sh ../trust-user-certs/service.sh; do
    rm -f "$TUC_ROOT/cmdline"
    out=$(cd "$TUC_MOD" && sh "$how" --config LOG_LEVEL 1)
    assert_eq "$out" "rc=0" "arguments kept ($how)"
    assert_grep "$TUC_MOD/service.sh --config LOG_LEVEL 1" "$TUC_ROOT/cmdline" "full path ($how)"
  done
}

test_log_level_0_writes_errors_only() {
  new_device 34
  v56_boot
  run_mod service.sh --config LOG_LEVEL 0 >/dev/null
  : >"$TUC_LOG"
  run_mod service.sh --sync >/dev/null
  assert_eq "$(cat "$TUC_LOG")" "" "log at level 0"
  run_mod service.sh --config LOG_LEVEL 1 >/dev/null
  run_mod service.sh --sync >/dev/null
  assert_grep "^=== .* Manual sync ===" "$TUC_LOG" "section line at level 1"
}

test_blank_in_a_name_hides_no_change() {
  new_device 34
  mkdir -p "$TUC_DATA/certs"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/copy  * $TEST_HASH.0"
  v56_boot
  for n in "$TEST_HASH.0" "copy  * $TEST_HASH.0"; do
    tr A B <"$TUC_REPO/tests/fixtures/test-ca.pem" >"$TUC_DATA/certs/$n"
    run_mod service.sh --sync >/dev/null
    cmp -s "$TUC_DATA/certs/$n" "$TUC_APEX/$n" || fail "changed '$n' not copied"
  done
}

# The subject hash costs several programs: once per custom certificate only.
test_sync_hashes_a_custom_certificate_once() {
  new_device 34
  mkdir -p "$TUC_DATA/certs"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  v56_boot
  n=$(sh -c '
    set -- --b64cmd
    . "$0" >/dev/null
    cert_name_ok() { echo x >>"$TUC_ROOT/hashed"; }
    mkdir -p "$TUC_ROOT/stage"
    copy_custom_certs "$TUC_ROOT/stage"
    wc -l <"$TUC_ROOT/hashed"
  ' "$TUC_MOD/service.sh")
  assert_eq "$((n))" 1 "subject hashes per certificate"
}

test_certs_id_follows_every_change_of_the_cards() {
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  v56_boot
  a=$(v56_st "$(run_mod service.sh --status)" CERTS_ID)
  [ -n "$a" ] || fail "CERTS_ID is empty"
  assert_eq "$(v56_st "$(run_mod service.sh --status)" CERTS_ID)" "$a" "nothing changed"
  mkdir -p "$TUC_DATA/certs"
  cp "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.1"
  b=$(v56_st "$(run_mod service.sh --status)" CERTS_ID)
  [ "$b" != "$a" ] || fail "certificate added, same CERTS_ID"
  run_mod service.sh --sync >/dev/null
  c=$(v56_st "$(run_mod service.sh --status)" CERTS_ID)
  [ "$c" != "$b" ] || fail "store changed, same CERTS_ID"
  echo "$TEST_HASH" >"$TUC_DATA/exclude_hashes"
  d=$(v56_st "$(run_mod service.sh --status)" CERTS_ID)
  [ "$d" != "$c" ] || fail "rule added, same CERTS_ID"
}

test_running_watcher_follows_the_log_level() {
  ev_has_read_t || { echo "no read -t in this sh: not run"; return 0; }
  for lv in 0 1; do
    new_device 34
    v56_boot
    ev_fake_busybox
    echo 4 >"$TUC_ROOT/life.1"
    mkdir -p "$TUC_DATA/certs"
    printf 'n\t%s\t%s\n' "$TUC_DATA/certs" x.0 >"$TUC_ROOT/events.1"
    echo "LOG_LEVEL=$((1 - lv))" >"$TUC_DATA/config"
    # The level changes when the watcher has already read its config.
    echo "change_missed() { echo LOG_LEVEL=$lv >\"\$CONFIG_FILE\"; return 1; }" >>"$TUC_MOD/sh/inject.sh"
    : >"$TUC_LOG"
    v56_watch events
    if [ "$lv" = 1 ]; then
      assert_grep "Change detected (1 event(s)" "$TUC_LOG" "level 0 to 1"
    else
      assert_no_grep "Change detected" "$TUC_LOG" "level 1 to 0"
    fi
  done
}
