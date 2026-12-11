# cacerts-added belongs to Android (uid system). A root-owned one (left by
# v3.1 and older) stopped Android from adding the first user certificate:
# the boot and the installer remove it when empty and give it back to
# system:system when it holds certificates; any other owner is left alone.
# The owner comes from a stat stand-in only: the real one differs by test
# leg (root in a container, the user on a host).

# ur_boot_hook <uid> - the boot's stat (CMD_STAT) reports <uid> as owner.
ur_boot_hook() {
  cat >"$TUC_ROOT/hooks.sh" <<HOOK
tuc_stat() {
  if [ "\$1 \$2" = "-c %u" ]; then echo $1; else command stat "\$@"; fi
}
CMD_STAT=tuc_stat
HOOK
}

# ur_install_stat <uid> - a stat first on PATH (this test's subshell only)
# that reports <uid> as owner, for the installer's plain stat call.
ur_install_stat() {
  _real=$(command -v stat)
  mkdir -p "$TUC_ROOT/bin"
  printf '#!/bin/sh\nif [ "$1 $2" = "-c %%u" ]; then echo %s; else exec %s "$@"; fi\n' "$1" "$_real" >"$TUC_ROOT/bin/stat"
  "$TUC_REAL_CHMOD" 755 "$TUC_ROOT/bin/stat"
  PATH="$TUC_ROOT/bin:$PATH"
  export PATH
}

test_boot_removes_an_empty_root_owned_user_dir() {
  new_device 33
  mkdir -p "$TUC_USER"
  ur_boot_hook 0
  run_mod service.sh
  assert_no_file "$TUC_USER" "empty root-owned dir left"
  assert_grep "Removed an empty root-owned" "$TUC_LOG" "logged"
}

test_boot_gives_a_root_owned_user_dir_back_to_system() {
  new_device 33
  user_cert test-ca.pem "$TEST_HASH.0"
  ur_boot_hook 0
  run_mod service.sh
  assert_file "$TUC_USER/$TEST_HASH.0" "certificate kept"
  assert_grep "^chown 1000:1000 $TUC_USER\$" "$TUC_CALLS" "owner changed to system"
  assert_grep "^chmod 0755 $TUC_USER\$" "$TUC_CALLS" "mode 0755"
  assert_grep "^restorecon $TUC_USER\$" "$TUC_CALLS" "label restored"
}

test_boot_leaves_a_system_owned_user_dir_alone() {
  new_device 33
  mkdir -p "$TUC_USER"
  ur_boot_hook 1000
  run_mod service.sh
  [ -d "$TUC_USER" ] || fail "empty system-owned dir removed"
  assert_no_grep " $TUC_USER\$" "$TUC_CALLS" "system-owned dir touched"
}

test_install_repairs_a_root_owned_user_dir() {
  new_device 33
  mkdir -p "$TUC_USER"
  ur_install_stat 0
  out=$(run_customize)
  assert_no_file "$TUC_USER" "empty root-owned dir left"
  case "$out" in *"Removed an empty root-owned cacerts-added"*) ;; *) fail "no message in: $out" ;; esac
  user_cert test-ca.pem "$TEST_HASH.0"
  : >"$TUC_CALLS"
  out=$(run_customize)
  assert_file "$TUC_USER/$TEST_HASH.0" "certificate kept"
  assert_grep "^chown 1000:1000 $TUC_USER\$" "$TUC_CALLS" "owner changed to system"
  assert_grep "^chmod 0755 $TUC_USER\$" "$TUC_CALLS" "mode 0755"
  case "$out" in *"Fixed the owner of cacerts-added"*) ;; *) fail "no message in: $out" ;; esac
}

test_install_leaves_a_system_owned_user_dir_alone() {
  new_device 33
  mkdir -p "$TUC_USER"
  ur_install_stat 1000
  run_customize >/dev/null
  [ -d "$TUC_USER" ] || fail "empty system-owned dir removed"
  assert_no_grep " $TUC_USER\$" "$TUC_CALLS" "system-owned dir touched"
}
