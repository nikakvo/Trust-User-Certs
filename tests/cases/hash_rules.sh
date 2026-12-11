# exclude_hashes lines are subject hashes, never paths.

test_hash_rule_cannot_leave_the_stage() {
  new_device 33
  mkdir -p "$TUC_DATA/certs"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/other-ca.pem" "$TUC_DATA/certs/$OTHER_HASH.0"
  printf '../certs/%s\n' "$OTHER_HASH" >"$TUC_DATA/exclude_hashes"
  in_mod 'stage_certs'
  assert_file "$TUC_DATA/certs/$OTHER_HASH.0" "custom cert deleted by a rule"
}

# A subject rule drops a user certificate, not the stock certificate it
# shadowed under the same file name: the stock one stays staged.
test_subject_rule_on_a_stock_named_user_cert_keeps_the_stock_cert() {
  new_device 34
  user_cert test-ca.pem 0000000a.0
  printf 'TUC Test Root\n' >"$TUC_DATA/exclude_subjects"
  run_mod post-fs-data.sh
  run_mod service.sh
  assert_eq "$(cat "$TUC_DATA/cert_stage/0000000a.0" 2>/dev/null)" "stock 0000000a" "stock cert staged"
  assert_eq "$(cat "$TUC_APEX/0000000a.0" 2>/dev/null)" "stock 0000000a" "stock cert live"
  assert_eq "$(count "$TUC_APEX")" 3 "store size"
  st=$(run_mod service.sh --status)
  assert_eq "$(printf '%s\n' "$st" | sed -n 's/^USER_EXCLUDED=//p')" 1 "USER_EXCLUDED"
  assert_eq "$(printf '%s\n' "$st" | sed -n 's/^USER_TRUSTED=//p')" 0 "USER_TRUSTED"
  assert_eq "$(run_mod service.sh --certs | cut -d'|' -f1,3)" "0000000a.0|x" "cert list"
}


# The stock certificate is staged again from the snapshot; a copy that comes
# up short stops the inject instead of leaving the name out of the store.
test_short_restore_of_the_stock_cert_injects_nothing() {
  new_device 34
  user_cert test-ca.pem 0000000a.0
  printf 'TUC Test Root\n' >"$TUC_DATA/exclude_subjects"
  cat >"$TUC_ROOT/hooks.sh" <<'H'
cp() {
  case "$#:$2" in 3:*/base_certs/0000000a.0) : >"$3/0000000a.0"; return 1 ;; esac
  command cp "$@"
}
H
  run_mod post-fs-data.sh
  run_mod service.sh
  assert_eq "$(stat_of INJECT_OK)" 0 "INJECT_OK"
  assert_grep "0000000a.0 was not copied whole" "$TUC_LOG" "short restore logged"
  assert_no_grep " $TUC_APEX " "$TUC_MOUNTS" "overlay mounted"
  assert_eq "$(cat "$TUC_APEX/0000000a.0")" "stock 0000000a" "stock store shows"
}

# A custom certificate shadows a user one of the same name: a subject rule
# that matches only the user one keeps the staged custom one.
test_subject_rule_on_a_shadowed_user_cert_keeps_the_custom_cert() {
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  mkdir -p "$TUC_DATA/certs"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/other-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  printf 'TUC Test Root\n' >"$TUC_DATA/exclude_subjects"
  run_mod post-fs-data.sh
  run_mod service.sh
  cmp -s "$TUC_APEX/$TEST_HASH.0" "$TUC_DATA/certs/$TEST_HASH.0" || fail "custom cert not live"
}

# With no base snapshot (the store was already overlaid, here by another
# module, when the snapshot was due) the stage comes from the live store. A
# subject rule on a stock-named user cert still leaves the stock cert staged.
test_subject_rule_keeps_the_stock_cert_staged_from_the_live_store() {
  new_device 34
  user_cert test-ca.pem 0000000a.0
  printf 'TUC Test Root\n' >"$TUC_DATA/exclude_subjects"
  in_mod 'is_mounted() { return 0; }; stage_certs'
  assert_eq "$(ls "$TUC_DATA/base_certs" 2>/dev/null | wc -l)" 0 "precondition: no snapshot"
  assert_eq "$(cat "$TUC_DATA/cert_stage/0000000a.0" 2>/dev/null)" "stock 0000000a" "stock cert staged"
  assert_eq "$(count "$TUC_DATA/cert_stage")" 3 "stage size"
}

# The live store can hold the excluded cert itself under that name (synced
# before the rule was added): that copy is not staged again.
test_subject_rule_does_not_restage_the_excluded_cert_from_the_live_store() {
  new_device 34
  user_cert test-ca.pem 0000000a.0
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_APEX/0000000a.0"
  printf 'TUC Test Root\n' >"$TUC_DATA/exclude_subjects"
  in_mod 'is_mounted() { return 0; }; stage_certs'
  assert_no_file "$TUC_DATA/cert_stage/0000000a.0" "excluded cert not staged"
  assert_eq "$(count "$TUC_DATA/cert_stage")" 2 "stage size"
}
