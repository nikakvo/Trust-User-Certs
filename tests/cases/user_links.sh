# The user certificate dir belongs to Android (uid system). A link there is
# not a certificate Android installed: staging must not follow it, or root
# copies the link's target (any root-only file) into the trust store every
# app can read. A link under a stock certificate's name leaves the stock one.

user_links_setup() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  printf 'root-only secret\n' >"$TUC_ROOT/secret"
  ln -s "$TUC_ROOT/secret" "$TUC_USER/$OTHER_HASH.0"
  ln -s "$TUC_ROOT/secret" "$TUC_USER/0000000a.0"
}

user_links_check() {
  assert_file "$TUC_DATA/cert_stage/$TEST_HASH.0" "$1: regular user cert staged"
  assert_no_file "$TUC_DATA/cert_stage/$OTHER_HASH.0" "$1: linked user cert staged"
  assert_eq "$(cat "$TUC_DATA/cert_stage/0000000a.0" 2>/dev/null)" "stock 0000000a" "$1: stock cert under a linked name"
}

test_user_cert_link_is_not_staged() {
  user_links_setup
  in_mod 'stage_certs' || fail "stage failed"
  user_links_check "with awk"
  rm -rf "$TUC_DATA/cert_stage"
  in_mod 'CMD_AWK=; stage_certs' || fail "stage failed without awk"
  user_links_check "without awk"
}

test_user_cert_link_never_reaches_the_store() {
  user_links_setup
  run_mod post-fs-data.sh
  assert_file "$TUC_SYS/$TEST_HASH.0" "user cert in the store"
  assert_no_grep 'root-only secret' "$TUC_SYS/$OTHER_HASH.0" "link target in the store"
  assert_eq "$(cat "$TUC_SYS/0000000a.0" 2>/dev/null)" "stock 0000000a" "stock cert in the store"
  return 0
}

# An excluded custom certificate gives way to the one it shadowed under that
# name: never to a link in the user dir.
test_excluded_custom_cert_does_not_restage_a_user_link() {
  new_device 33
  mkdir -p "$TUC_DATA/certs"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  mkdir -p "$TUC_USER"
  printf 'root-only secret\n' >"$TUC_ROOT/secret"
  ln -s "$TUC_ROOT/secret" "$TUC_USER/$TEST_HASH.0"
  printf 'TUC Test Root\n' >"$TUC_DATA/exclude_subjects"
  in_mod 'stage_certs' || fail "stage failed"
  assert_no_file "$TUC_DATA/cert_stage/$TEST_HASH.0" "excluded custom cert or the user link staged"
  assert_eq "$(count "$TUC_DATA/cert_stage")" 3 "stock certs kept"
}

# Only the user dir drops links: a stock store whose entries are links is
# still size-checked, so a truncated snapshot of it mounts nothing.
test_linked_stock_store_is_still_size_checked() {
  for dest in base_certs cert_stage; do
    new_device 33
    mkdir -p "$TUC_ROOT/stock"
    for s in 0000000a 0000000b 0000000c; do
      mv "$TUC_SYS/$s.0" "$TUC_ROOT/stock/$s.0"
      ln -s "$TUC_ROOT/stock/$s.0" "$TUC_SYS/$s.0"
    done
    user_cert test-ca.pem "$TEST_HASH.0"
    TUC_CP_FAIL_DEST=$dest TUC_CP_FAIL_MODE=truncate
    export TUC_CP_FAIL_DEST TUC_CP_FAIL_MODE
    run_mod post-fs-data.sh
    assert_eq "$(cat "$TUC_MOUNTS")" "" "$dest: nothing mounted"
    assert_grep "not copied whole" "$TUC_LOG" "$dest: truncation detected"
  done
}
