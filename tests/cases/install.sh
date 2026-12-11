# customize.sh (the installer) in the fake root: every literal device path
# is redirected into it, the root manager's helpers are stubs.

run_customize() {
  _rc_copy="$TUC_ROOT/customize.sh"
  sed -e "s|/data/|$TUC_ROOT/data/|g" -e "s|/mnt/|$TUC_ROOT/mnt/|g" -e "s|/proc/mounts|$TUC_MOUNTS|g" \
    "$TUC_REPO/customize.sh" >"$_rc_copy"
  # Refuse to run with any device path left outside the fake root.
  if grep -n -E '(^|[^A-Za-z0-9_.-])/(data|mnt|system|apex|sbin)(/|"|$)' "$_rc_copy" | grep -v '^[0-9]*: *#'; then
    fail "customize.sh copy still holds a device path"
    return 1
  fi
  [ -n "$TUC_MOD" ] && [ -d "$TUC_MOD" ] || { fail "no MODPATH"; return 1; }
  sh -c '
    ui_print() { printf "%s\n" "$1"; }
    set_perm() { :; }
    set_perm_recursive() { :; }
    MODPATH=$1
    . "$2"
  ' sh "$TUC_MOD" "$_rc_copy"
}

test_install_does_not_import_the_shell_writable_dir() {
  new_device 33
  mkdir -p "$TUC_ROOT/data/local/tmp/cert"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_ROOT/data/local/tmp/cert/$TEST_HASH.0"
  out=$(run_customize)
  assert_no_file "$TUC_DATA/certs/$TEST_HASH.0" "imported into the root-only dir"
  assert_file "$TUC_ROOT/data/local/tmp/cert/$TEST_HASH.0" "old dir left alone"
  case "$out" in *"not imported"*) ;; *) fail "no warning in: $out" ;; esac
}

test_install_clears_the_guard_marker() {
  new_device 33
  echo 3 >"$TUC_DATA/boot_fail_count"
  run_mod post-fs-data.sh
  assert_file "$TUC_DATA/blocked" "precondition: marker written"
  run_customize >/dev/null
  assert_eq "$(cat "$TUC_DATA/boot_fail_count")" 0 "counter reset by the installer"
  assert_no_file "$TUC_DATA/blocked" "marker removed by the installer"
  assert_eq "$(run_mod service.sh --status | sed -n 's/^BLOCKED=//p')" 0 "status not blocked"
}

# An update keeps the user's settings: the config (a missing key gets its
# default), both rule files and the custom certificates.
test_update_keeps_config_rules_and_custom_certs() {
  new_device 33
  printf 'LIVE_SYNC=0\n' >"$TUC_DATA/config"
  printf '# mine\n%s\n' "$OTHER_HASH" >"$TUC_DATA/exclude_hashes"
  printf 'My Proxy CA\n' >"$TUC_DATA/exclude_subjects"
  mkdir -p "$TUC_DATA/certs"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0"
  out=$(run_customize)
  case "$out" in *"Keeping existing configuration"*) ;; *) fail "no keep message in: $out" ;; esac
  assert_eq "$(tr '\n' ' ' <"$TUC_DATA/config")" "LIVE_SYNC=0 LOG_LEVEL=1 " "config kept, missing key added"
  assert_eq "$(tr '\n' ' ' <"$TUC_DATA/exclude_hashes")" "# mine $OTHER_HASH " "exclude_hashes kept"
  assert_eq "$(cat "$TUC_DATA/exclude_subjects")" "My Proxy CA" "exclude_subjects kept"
  cmp -s "$TUC_REPO/tests/fixtures/test-ca.pem" "$TUC_DATA/certs/$TEST_HASH.0" || fail "custom cert changed or gone"
}

test_fresh_install_writes_the_defaults() {
  new_device 33
  rm -f "$TUC_DATA/config"
  out=$(run_customize)
  case "$out" in *"Writing default configuration"*) ;; *) fail "no default message in: $out" ;; esac
  assert_eq "$(tr '\n' ' ' <"$TUC_DATA/config")" "LIVE_SYNC=1 LOG_LEVEL=1 " "default config"
  assert_grep '^47ec1af8$' "$TUC_DATA/exclude_hashes" "default hash rule"
  assert_grep '^Guard Personal Intermediate$' "$TUC_DATA/exclude_subjects" "default subject rule"
}
