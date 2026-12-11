# A new tmpfs is 0755 from the moment it is mounted (the default 1777 lets
# any uid add a file until the permissions are fixed); a mount that refuses
# the option still gets a tmpfs, by the plain call.

tmpfs_calls() { grep -c "^mount -t tmpfs .*$1\$" "$TUC_CALLS"; }

test_tmpfs_is_mounted_with_mode_0755() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  assert_grep "^mount -t tmpfs -o mode=0755 tmpfs $TUC_SYS\$" "$TUC_CALLS" "SDK 33: store tmpfs mode"
  assert_eq "$(tmpfs_calls "$TUC_SYS")" 1 "SDK 33: tmpfs mount calls"
  assert_file "$TUC_SYS/$TEST_HASH.0" "SDK 33: injected"
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  run_mod service.sh
  assert_grep "^mount -t tmpfs -o mode=0755 tmpfs $TUC_ROOT/mnt/tuc_stage\$" "$TUC_CALLS" "SDK 34: staging tmpfs mode"
  assert_eq "$(tmpfs_calls "$TUC_ROOT/mnt/tuc_stage")" 1 "SDK 34: tmpfs mount calls"
  assert_file "$TUC_APEX/$TEST_HASH.0" "SDK 34: injected"
}

test_refused_mode_option_falls_back_to_a_plain_tmpfs() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  TUC_MOUNT_FAIL=mode
  export TUC_MOUNT_FAIL
  run_mod post-fs-data.sh
  assert_grep "^mount -t tmpfs tmpfs $TUC_SYS\$" "$TUC_CALLS" "SDK 33: plain call after the refused option"
  assert_eq "$(grep -c " $TUC_SYS " "$TUC_MOUNTS")" 1 "SDK 33: one tmpfs on the store"
  assert_file "$TUC_SYS/$TEST_HASH.0" "SDK 33: injected"
  assert_eq "$(stat_of INJECT_OK)" 1 "SDK 33: inject ok"
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  TUC_MOUNT_FAIL=mode
  export TUC_MOUNT_FAIL
  run_mod post-fs-data.sh
  run_mod service.sh
  assert_grep "^mount -t tmpfs tmpfs $TUC_ROOT/mnt/tuc_stage\$" "$TUC_CALLS" "SDK 34: plain call after the refused option"
  assert_file "$TUC_APEX/$TEST_HASH.0" "SDK 34: injected"
  assert_eq "$(stat_of INJECT_OK)" 1 "SDK 34: inject ok"
}

# The plain call gives the kernel's default 1777: the dir must be 0755 again
# before the first certificate is copied in, or any uid could add one that
# then goes into the trust store. The hooks give a plain tmpfs that 1777 and
# record the dir's mode at each copy into the store or the staging tmpfs.
fill_mode_hooks() {
  cat >"$TUC_ROOT/hooks.sh" <<'H'
mount() {
  command mount "$@" || return
  case "$*" in
    "-t tmpfs tmpfs "*) "$TUC_REAL_CHMOD" 1777 "$4" ;;
  esac
}
cp() {
  for _tk_a in "$@"; do _tk_last=$_tk_a; done
  case "${_tk_last%/}" in
    "$SYSTEM_CERT_DIR" | "$TEMP_MOUNT")
      printf '%s %s\n' "${_tk_last%/}" "$(stat -c %a "${_tk_last%/}")" >>"$R/fill-modes" ;;
  esac
  command cp "$@"
}
H
}

test_fallback_tmpfs_is_0755_before_the_first_copy() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  fill_mode_hooks
  TUC_MOUNT_FAIL=mode
  export TUC_MOUNT_FAIL
  run_mod post-fs-data.sh
  assert_eq "$(sed -n "s|^$TUC_SYS ||p" "$TUC_ROOT/fill-modes" | head -n 1)" 755 "SDK 33: store mode at the first copy"
  assert_file "$TUC_SYS/$TEST_HASH.0" "SDK 33: injected"
  new_device 34
  user_cert test-ca.pem "$TEST_HASH.0"
  fill_mode_hooks
  TUC_MOUNT_FAIL=mode
  export TUC_MOUNT_FAIL
  run_mod post-fs-data.sh
  run_mod service.sh
  assert_eq "$(sed -n "s|^$TUC_ROOT/mnt/tuc_stage ||p" "$TUC_ROOT/fill-modes" | head -n 1)" 755 "SDK 34: staging tmpfs mode at the first copy"
  assert_file "$TUC_APEX/$TEST_HASH.0" "SDK 34: injected"
}

# A fallback tmpfs that cannot be made 0755 is taken off again: the stock
# store shows, nothing is copied into a world-writable dir.
test_fallback_tmpfs_that_stays_open_is_unmounted() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  printf '%s\n' 'chmod() { [ "$1 $2" = "0755 $SYSTEM_CERT_DIR" ] && return 1; command chmod "$@"; }' >"$TUC_ROOT/hooks.sh"
  TUC_MOUNT_FAIL=mode
  export TUC_MOUNT_FAIL
  run_mod post-fs-data.sh
  assert_eq "$(grep -c " $TUC_SYS " "$TUC_MOUNTS")" 0 "no tmpfs left on the store"
  assert_file "$TUC_SYS/0000000a.0" "stock store back"
  assert_no_file "$TUC_SYS/$TEST_HASH.0" "nothing copied in"
  assert_eq "$(stat_of INJECT_OK)" 0 "inject not ok"
}

# A file added to the plain tmpfs before it was made 0755 (another uid racing
# the chmod) must never reach the trust store: a fallback tmpfs that is not
# empty is taken off again.
test_fallback_tmpfs_with_a_planted_file_is_unmounted() {
  for sdk in 33 34; do
    new_device "$sdk"
    user_cert test-ca.pem "$TEST_HASH.0"
    printf '%s\n' 'mount() { command mount "$@" || return; case "$*" in "-t tmpfs tmpfs "*) printf "planted\n" >"$4/deadbeef.0" ;; esac; }' >"$TUC_ROOT/hooks.sh"
    TUC_MOUNT_FAIL=mode
    export TUC_MOUNT_FAIL
    run_mod post-fs-data.sh
    [ "$sdk" = 34 ] && run_mod service.sh
    if [ "$sdk" = 33 ]; then store=$TUC_SYS; else store=$TUC_APEX; fi
    assert_no_file "$store/deadbeef.0" "SDK $sdk: planted file in the store"
    assert_file "$store/0000000a.0" "SDK $sdk: stock store kept"
    assert_eq "$(grep -c -e " $TUC_SYS " -e " $TUC_ROOT/mnt/tuc_stage " "$TUC_MOUNTS")" 0 "SDK $sdk: no tmpfs left"
    assert_eq "$(stat_of INJECT_OK)" 0 "SDK $sdk: inject not ok"
  done
}

# The writer may still hold the planted file open, so a plain umount of that
# tmpfs fails (busy): the lazy one still takes it off the store.
test_busy_fallback_tmpfs_is_still_unmounted() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  printf '%s\n' 'mount() { command mount "$@" || return; case "$*" in "-t tmpfs tmpfs "*) printf "planted\n" >"$4/deadbeef.0" ;; esac; }' \
    'umount() { [ "$1" = "$SYSTEM_CERT_DIR" ] && return 1; command umount "$@"; }' >"$TUC_ROOT/hooks.sh"
  TUC_MOUNT_FAIL=mode
  export TUC_MOUNT_FAIL
  run_mod post-fs-data.sh
  assert_eq "$(grep -c " $TUC_SYS " "$TUC_MOUNTS")" 0 "no tmpfs left on the store"
  assert_file "$TUC_SYS/0000000a.0" "stock store back"
  assert_no_file "$TUC_SYS/deadbeef.0" "planted file in the store"
  assert_eq "$(stat_of INJECT_OK)" 0 "inject not ok"
}
