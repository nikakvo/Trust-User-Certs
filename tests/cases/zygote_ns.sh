# Android 14+: the overlay reaches zygote64 and the apps forked from it, found
# by argv0 (on HyperOS zygote64's comm is "main", so a pgrep by name found
# only webview_zygote and per-app zygotes); verify checks the zygote side.

fake_proc() { # fake_proc <pid> <ppid> <comm> <argv0> [pid whose namespace it shares]
  mkdir -p "$TUC_ROOT/proc/$1/ns"
  printf '%s\000-Xzygote\000' "$4" >"$TUC_ROOT/proc/$1/cmdline"
  printf '%s (%s) S %s 0 0 0\n' "$1" "$3" "$2" >"$TUC_ROOT/proc/$1/stat"
  if [ -n "$5" ]; then
    ln -s "../$5/mountinfo" "$TUC_ROOT/proc/$1/mountinfo"
    ln -s "mnt:[40265$5]" "$TUC_ROOT/proc/$1/ns/mnt"
  else
    : >"$TUC_ROOT/proc/$1/mountinfo"
    ln -s "mnt:[40265$1]" "$TUC_ROOT/proc/$1/ns/mnt"
  fi
}

hyperos_procs() {
  fake_proc 1 0 init /system/bin/init
  fake_proc 3052 1 main zygote64
  fake_proc 905 1 webview_zygote webview_zygote
  fake_proc 15110 1 2pmobile_zygote com.paypal_zygote
  fake_proc 5000 3052 com.miui.home com.miui.home
  fake_proc 5001 3052 "com.qti phone" com.qti.phone
  fake_proc 6000 905 isolated com.android.webview:sandboxed
  # usap64 children of zygote64 share its namespace (seen on the phone)
  fake_proc 12665 3052 usap64 usap64 3052
  fake_proc 12666 3052 usap64 usap64 3052
}

test_zygote_found_by_argv0() {
  new_device 34
  hyperos_procs
  assert_eq "$(in_mod 'zygote_pids')" "3052" "zygote_pids"
  assert_eq "$(in_mod 'ns_pids' | tr '\n' ' ')" "1 3052 5000 5001 " "ns_pids (one per namespace)"
  assert_eq "$(in_mod 'ns_pids_all' | sort -n | tr '\n' ' ')" "1 3052 5000 5001 12665 12666 " "ns_pids_all"
}

blocked_boot_34() {
  new_device 34
  hyperos_procs
  user_cert test-ca.pem "$TEST_HASH.0"
  echo 3 >"$TUC_DATA/boot_fail_count"
  run_mod post-fs-data.sh
  run_mod service.sh
  : >"$TUC_CALLS"
}

test_force_inject_reaches_zygote64_and_apps() {
  blocked_boot_34
  out=$(run_mod service.sh --force-inject)
  assert_eq "$out" "rc=0" "force inject rc"
  for p in 1 3052 5000 5001; do
    assert_grep " $TUC_APEX " "$TUC_ROOT/proc/$p/mountinfo" "overlay in pid $p"
  done
  for p in 905 15110 6000; do
    assert_no_grep " $TUC_APEX " "$TUC_ROOT/proc/$p/mountinfo" "overlay in non-app pid $p"
  done
  assert_eq "$(stat_of BLOCKED)" 0 "guard lifted"
}

test_reinject_does_not_stack() {
  blocked_boot_34
  run_mod service.sh --force-inject >/dev/null
  in_mod 'inject_high' >/dev/null || fail "second inject_high failed"
  for p in 1 3052 5000; do
    assert_eq "$(grep -c " $TUC_APEX " "$TUC_ROOT/proc/$p/mountinfo")" 1 "mounts in pid $p"
  done
}

test_shared_namespace_gets_one_bind() {
  blocked_boot_34
  run_mod service.sh --force-inject >/dev/null
  # zygote64 and its two usap64 share one namespace: exactly one mount
  assert_eq "$(grep -c " $TUC_APEX " "$TUC_ROOT/proc/3052/mountinfo")" 1 "mounts in zygote64's namespace"
  assert_no_grep "/12665/ns/mnt" "$TUC_CALLS" "nsenter into a usap pid"
}

test_stacked_mount_is_trimmed() {
  blocked_boot_34
  # a bind that propagated in after the namespace was handled
  printf '7 1 0:7 / %s rw - tmpfs tmpfs rw\n' "$TUC_APEX" >>"$TUC_ROOT/proc/5000/mountinfo"
  printf '7 1 0:7 / %s rw - tmpfs tmpfs rw\n' "$TUC_APEX" >>"$TUC_ROOT/proc/5000/mountinfo"
  in_mod 'ns_trim 5000 "$APEX_CONSCRYPT_DIR"'
  assert_eq "$(grep -c " $TUC_APEX " "$TUC_ROOT/proc/5000/mountinfo")" 1 "trimmed to one"
  printf '7 1 0:7 / %s rw - tmpfs tmpfs rw\n' "$TUC_APEX" >>"$TUC_ROOT/proc/5001/mountinfo"
  printf '7 1 0:7 / %s rw - tmpfs tmpfs rw\n' "$TUC_APEX" >>"$TUC_ROOT/proc/5001/mountinfo"
  assert_eq "$(in_mod 'pids_with_stacked_mount "$APEX_CONSCRYPT_DIR" 1 3052 5000 5001')" "5001" "stacked detection"
}

test_bind_skips_a_namespace_without_the_new_set() {
  blocked_boot_34
  # A namespace that does not see the staging tmpfs must not get the empty
  # dir bound over its trust store. There the staging path is an empty dir.
  mkdir -p "$TUC_ROOT/mnt/tuc_stage"
  in_mod 'ns_bind 5001 no-such-file ""'
  assert_eq "$?" 1 "ns_bind rc without the new set"
  assert_no_grep " $TUC_APEX " "$TUC_ROOT/proc/5001/mountinfo" "bound without the new set"
}

test_unmount_clears_every_namespace() {
  blocked_boot_34
  run_mod service.sh --force-inject >/dev/null
  # a second bind stacked in one app namespace
  printf '7 1 0:7 / %s rw - tmpfs tmpfs rw\n' "$TUC_APEX" >>"$TUC_ROOT/proc/5000/mountinfo"
  in_mod 'unmount_apex_overlay ""'
  for p in 1 3052 5000 5001; do
    assert_no_grep " $TUC_APEX " "$TUC_ROOT/proc/$p/mountinfo" "overlay left in pid $p"
  done
}

test_verify_fails_without_the_zygote_overlay() {
  new_device 34
  hyperos_procs
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  run_mod service.sh
  assert_eq "$(stat_of INJECT_OK)" 1 "precondition: injected"
  : >"$TUC_ROOT/proc/3052/mountinfo"
  in_mod 'CMD_NSENTER=""; verify_inject' && fail "verify passed with zygote64 on the stock store"
  assert_grep "no overlay in zygote pid 3052" "$TUC_LOG" "zygote miss logged"
  # Force Inject repairs it: the refresh fails verification, the rebuild binds.
  out=$(run_mod service.sh --force-inject)
  assert_eq "$out" "rc=0" "force inject repairs"
  assert_grep " $TUC_APEX " "$TUC_ROOT/proc/3052/mountinfo" "zygote64 has the overlay again"
}

test_stale_staging_mount_is_released_everywhere() {
  blocked_boot_34
  # As seen on the phone: the staging tmpfs propagated into init and zygote64
  # and stayed there after the inject.
  for p in 1 3052; do
    printf '9 1 0:9 / %s rw - tmpfs tmpfs rw\n' "$TUC_ROOT/mnt/tuc_stage" >>"$TUC_ROOT/proc/$p/mountinfo"
  done
  run_mod service.sh --force-inject >/dev/null
  for p in 1 3052; do
    assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_ROOT/proc/$p/mountinfo" "staging mount left in pid $p"
  done
  assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_MOUNTS" "staging mount left"
}

test_versioned_dir_bound_in_app_namespaces() {
  new_device 34
  hyperos_procs
  mkdir -p "$TUC_ROOT/apex/com.android.conscrypt@340000000/cacerts"
  user_cert test-ca.pem "$TEST_HASH.0"
  echo 3 >"$TUC_DATA/boot_fail_count"
  run_mod post-fs-data.sh
  run_mod service.sh
  run_mod service.sh --force-inject >/dev/null
  v="$TUC_ROOT/apex/com.android.conscrypt@340000000/cacerts"
  for p in 3052 5000; do
    assert_grep " $v " "$TUC_ROOT/proc/$p/mountinfo" "versioned dir in pid $p"
  done
  in_mod 'inject_high' >/dev/null || fail "second inject_high failed"
  assert_eq "$(grep -c " $v " "$TUC_ROOT/proc/5000/mountinfo")" 1 "versioned mounts in pid 5000"
}

test_vanished_process_is_silent() {
  new_device 34
  hyperos_procs
  mkdir -p "$TUC_ROOT/proc/7777"  # gone between the glob and the read: no stat
  err=$(in_mod 'ns_pids' 2>&1 >/dev/null)
  assert_eq "$err" "" "stderr of ns_pids"
}

test_ns_lists_without_awk_match() {
  new_device 34
  hyperos_procs
  a=$(in_mod 'ns_pids' | tr '\n' ' ')
  b=$(in_mod 'CMD_AWK=""; ns_pids' | tr '\n' ' ')
  assert_eq "$b" "$a" "shell fallback gives the same namespaces"
  assert_eq "$a" "1 3052 5000 5001 " "namespaces"
}

# The staging tmpfs propagates into init and zygote64 when it is mounted (seen
# on the phone). An inject that fails after that point must release it there
# too, not only in its own namespace.
staging_propagates() {
  blocked_boot_34
  TUC_MOUNT_PROPAGATE="$TUC_ROOT/proc/1/mountinfo $TUC_ROOT/proc/3052/mountinfo"
  export TUC_MOUNT_PROPAGATE
}

test_failed_copy_releases_the_staging_mount_everywhere() {
  staging_propagates
  TUC_CP_FAIL_DEST=tuc_stage TUC_CP_FAIL_MODE=partial
  export TUC_CP_FAIL_DEST TUC_CP_FAIL_MODE
  out=$(run_mod service.sh --force-inject)
  unset TUC_CP_FAIL_DEST TUC_CP_FAIL_MODE
  assert_eq "$out" "rc=1" "force inject rc"
  for p in 1 3052; do
    assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_ROOT/proc/$p/mountinfo" "staging mount left in pid $p"
  done
  assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_MOUNTS" "staging mount left"
}

test_failed_bind_releases_the_staging_mount_everywhere() {
  staging_propagates
  TUC_MOUNT_FAIL=bind
  export TUC_MOUNT_FAIL
  out=$(run_mod service.sh --force-inject)
  unset TUC_MOUNT_FAIL
  assert_eq "$out" "rc=1" "force inject rc"
  for p in 1 3052; do
    assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_ROOT/proc/$p/mountinfo" "staging mount left in pid $p"
  done
  assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_MOUNTS" "staging mount left"
}

# system_server forked between the pid list and the bind in zygote64: it left
# with the stock view, and still has zygote64's command line (v5.6 retest).
late_fork() { # late_fork <argv0>: pid 4022 shows up after the first pid list
  fake_proc 4022 3052 main "$1"
  mv "$TUC_ROOT/proc/4022" "$TUC_ROOT/late"
  cat >"$TUC_ROOT/hooks.sh" <<'EOF'
ns_run() {
  : >"$1"
  for p in $2; do "$3" "$p" "$4" "$5"; echo "$p $?" >>"$1"; done
  [ "$3" = ns_bind ] && [ -d "$R/late" ] && mv "$R/late" "$R/proc/4022"
  return 0
}
EOF
}

test_process_forked_during_the_inject_gets_the_overlay() {
  for name in zygote64 system_server; do
    new_device 34
    hyperos_procs
    user_cert test-ca.pem "$TEST_HASH.0"
    late_fork "$name"
    run_mod post-fs-data.sh
    run_mod service.sh
    assert_grep " $TUC_APEX " "$TUC_ROOT/proc/4022/mountinfo" "overlay in the late $name"
    assert_eq "$(grep -c " $TUC_APEX " "$TUC_ROOT/proc/3052/mountinfo")" 1 "mounts in zygote64"
    assert_eq "$(stat_of INJECT_OK)" 1 "INJECT_OK ($name)"
    assert_no_grep "No overlay in pid" "$TUC_LOG" "done by the inject itself"
  done
}

# A running phone where system_server missed it (a boot with v5.5).
lost_system_server() {
  new_device 34
  hyperos_procs
  fake_proc 4022 3052 system_server system_server
  user_cert test-ca.pem "$TEST_HASH.0"
  run_mod post-fs-data.sh
  run_mod service.sh
  : >"$TUC_ROOT/proc/4022/mountinfo"
  : >"$TUC_CALLS"
}

test_sync_mounts_the_overlay_system_server_lacks() {
  for cmd in --sync --force-inject; do
    lost_system_server
    out=$(run_mod service.sh $cmd)
    assert_eq "$out" "rc=0" "$cmd"
    assert_grep "No overlay in pid 4022" "$TUC_LOG" "logged"
    for p in 1 3052 4022 5000; do
      assert_eq "$(grep -c " $TUC_APEX " "$TUC_ROOT/proc/$p/mountinfo")" 1 "$cmd: mounts in pid $p"
    done
    assert_no_grep "umount.* $TUC_APEX" "$TUC_CALLS" "$cmd: active overlay not touched"
    assert_no_grep " $TUC_ROOT/mnt/tuc_stage " "$TUC_MOUNTS" "$cmd: staging mount left"
    assert_file "$TUC_APEX/$TEST_HASH.0" "$cmd: store"
    [ ! -d "$TUC_ROOT/mnt/tuc_stage" ] || fail "$cmd: staging dir left"
  done
}

test_sync_without_a_missing_overlay_mounts_nothing() {
  lost_system_server
  run_mod service.sh --sync >/dev/null
  : >"$TUC_CALLS"
  run_mod service.sh --sync >/dev/null
  assert_no_grep "^mount " "$TUC_CALLS" "no mount"
  assert_no_grep "^nsenter " "$TUC_CALLS" "no nsenter"
}

test_unreachable_system_server_is_a_warning() {
  lost_system_server
  echo 'CMD_NSENTER=""' >"$TUC_ROOT/hooks.sh"
  out=$(run_mod service.sh --sync)
  assert_eq "$out" "rc=0" "apps are fine"
  assert_grep "system_server (pid 4022) still uses the stock trust store" "$TUC_LOG" "warned"
}
