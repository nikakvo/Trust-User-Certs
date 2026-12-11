# action.sh - the root manager's Action button: the status, then one sync.

action_device() {
  new_device "$1"
  "$TUC_REAL_CP" "$TUC_REPO/action.sh" "$TUC_MOD/"
}

test_action_shows_the_status_and_syncs() {
  action_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  run_mod service.sh
  user_cert other-ca.pem "$OTHER_HASH.0"
  out=$(run_mod action.sh)
  rc=$?
  printf '%s\n' "$out" >"$TUC_ROOT/action.out"
  assert_eq "$rc" 0 "exit code"
  assert_grep "^TrustUserCerts v" "$TUC_ROOT/action.out" "version line"
  assert_grep "^Status: PARTIAL - not every certificate is in the store$" "$TUC_ROOT/action.out" "state (status read before the sync)"
  assert_grep "^Store: 4 certificates (apex)$" "$TUC_ROOT/action.out" "store line"
  assert_grep "^User certificates: 1/2 trusted$" "$TUC_ROOT/action.out" "user line (status read before the sync)"
  assert_grep "^Live Sync: off$" "$TUC_ROOT/action.out" "Live Sync line"
  assert_grep "^Fail counter: 0/3$" "$TUC_ROOT/action.out" "fail counter line"
  assert_grep "^Sync complete$" "$TUC_ROOT/action.out" "sync result"
  assert_file "$TUC_APEX/$OTHER_HASH.0" "the new cert reached the store"
  assert_grep "Manual sync" "$TUC_LOG" "the sync ran through service.sh --sync"
  run_mod action.sh >"$TUC_ROOT/action.out"
  assert_grep "^Status: WORKING$" "$TUC_ROOT/action.out" "state after the sync"
  assert_grep "^User certificates: 2/2 trusted$" "$TUC_ROOT/action.out" "user line after the sync"
}

test_action_does_not_inject_while_blocked() {
  action_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  echo 3 >"$TUC_DATA/boot_fail_count"
  run_mod post-fs-data.sh
  out=$(run_mod action.sh)
  rc=$?
  printf '%s\n' "$out" >"$TUC_ROOT/action.out"
  assert_eq "$rc" 1 "exit code"
  assert_grep "^Status: BLOCKED" "$TUC_ROOT/action.out" "state"
  assert_grep "^Sync skipped - the bootloop guard is active" "$TUC_ROOT/action.out" "sync result"
  assert_eq "$(cat "$TUC_MOUNTS")" "" "nothing mounted"
  assert_file "$TUC_DATA/blocked" "the guard stays active"
}

test_action_reports_custom_certs_and_a_wrong_name() {
  action_device 33
  mkdir -p "$TUC_DATA/certs"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/other-ca.pem" "$TUC_DATA/certs/12345678.0"
  run_mod post-fs-data.sh
  out=$(run_mod action.sh)
  printf '%s\n' "$out" >"$TUC_ROOT/action.out"
  assert_grep "^Status: PARTIAL - 1 certificate(s) with a wrong file name$" "$TUC_ROOT/action.out" "state"
  assert_grep "^Store: 4 certificates (system)$" "$TUC_ROOT/action.out" "store line"
  assert_grep "^Custom certificates: 0/1 trusted$" "$TUC_ROOT/action.out" "custom line"
}

# The manager may run it as `cd <module dir> && sh ./action.sh`. The sync it
# starts must still name the module in its command line: locks and the
# watcher are told apart from other processes by that.
test_action_run_by_a_relative_path_keeps_the_module_path() {
  action_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  run_mod service.sh
  cat >"$TUC_ROOT/hooks.sh" <<'HOOK'
lock_release() {
  if [ "$1" = "$SYNC_LOCK" ]; then
    if lock_owner_alive "$(cat "$1/pid" 2>/dev/null)"; then echo live; else echo stale; fi >>"$R/owner.log"
  fi
  rm -rf "$1" 2>/dev/null
  return 0
}
HOOK
  out=$(cd "$TUC_MOD" && sh ./action.sh)
  printf '%s\n' "$out" >"$TUC_ROOT/action.out"
  assert_grep "^Status: WORKING$" "$TUC_ROOT/action.out" "state"
  assert_grep "^Sync complete$" "$TUC_ROOT/action.out" "sync result"
  assert_eq "$(cat "$TUC_ROOT/owner.log" 2>/dev/null)" "live" "the sync holds the sync lock as a live module process"
}

# A wrong file name is named in the output with the name Android needs, for a
# name of the wrong shape and for one that only looks right. The tool
# prefixes are two words, as with a busybox applet: action.sh's own IFS and
# globbing must not reach the listing.
test_action_names_each_wrong_file_name() {
  action_device 34
  mkdir -p "$TUC_DATA/certs"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/other-ca.pem" "$TUC_DATA/certs/12345678.0"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/proxy.pem"
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  run_mod service.sh
  cat >"$TUC_ROOT/hooks.sh" <<'HOOK'
CMD_OD="env od" CMD_AWK="env awk" CMD_MD5SUM="env md5sum" CMD_BASE64="env base64"
HOOK
  out=$(run_mod action.sh)
  printf '%s\n' "$out" >"$TUC_ROOT/action.out"
  assert_grep "^Status: PARTIAL - 2 certificate(s) with a wrong file name$" "$TUC_ROOT/action.out" "state"
  assert_eq "$(sed -n '/^Wrong file name/,/^[^ W]/p' "$TUC_ROOT/action.out" | grep -v '^[^ W]' | tr '\n' '|')" \
    "Wrong file name (Android ignores these files):|  custom 12345678.0: rename it to $OTHER_HASH.0|  custom proxy.pem: rename it to $TEST_HASH.0|" \
    "wrong names listed"
  assert_no_grep "$TEST_HASH.0: " "$TUC_ROOT/action.out" "a correctly named cert is not listed"
}

# A user-store file is Android's: its line says the name Android looks up.
# A custom file that is no certificate gets the naming rule instead.
test_action_names_a_user_cert_and_a_non_certificate() {
  action_device 33
  mkdir -p "$TUC_DATA/certs"
  printf 'not a certificate\n' >"$TUC_DATA/certs/junk.txt"
  user_cert test-ca.pem 12345678.0
  run_mod post-fs-data.sh
  out=$(run_mod action.sh)
  printf '%s\n' "$out" >"$TUC_ROOT/action.out"
  assert_grep "^  custom junk.txt: is not named <subject_hash_old>.0$" "$TUC_ROOT/action.out" "non-certificate line"
  assert_grep "^  user 12345678.0: Android looks it up as $TEST_HASH.0$" "$TUC_ROOT/action.out" "user-store line"
}
