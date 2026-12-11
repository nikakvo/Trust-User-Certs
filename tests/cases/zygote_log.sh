# The boot log tells a zygote timeout from a ready zygote.

# zygote_proc <pid> <comm> <argv0> - one process in the fake /proc.
zygote_proc() {
  mkdir -p "$TUC_ROOT/proc/$1"
  printf '%s\000-Xzygote\000' "$3" >"$TUC_ROOT/proc/$1/cmdline"
  printf '%s (%s) S 1 0 0 0\n' "$1" "$2" >"$TUC_ROOT/proc/$1/stat"
}

test_zygote_timeout_is_not_logged_as_ready() {
  new_device 33
  run_mod service.sh
  assert_no_grep "Zygote ready" "$TUC_LOG" "timeout logged as ready"
  assert_grep "Zygote not seen" "$TUC_LOG" "timeout logged"
  new_device 33
  zygote_proc 4242 zygote zygote
  run_mod service.sh
  assert_grep "Zygote ready" "$TUC_LOG" "ready logged"
}

# zygote64 whose process name is "main" (seen on HyperOS) is found by its
# command line: the boot does not wait out the 60 s timeout for it.
test_boot_finds_zygote_by_command_line() {
  new_device 34
  zygote_proc 3052 main zygote64
  run_mod service.sh
  assert_grep "Zygote ready after 0s" "$TUC_LOG" "zygote64 named main found"
  assert_no_grep "Zygote not seen" "$TUC_LOG" "timeout logged"
}
