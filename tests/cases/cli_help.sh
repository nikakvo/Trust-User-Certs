# service.sh --help / -h and an unknown command: the command list, with rc=
# as the last line (the legacy WebUI bridge keeps only that one).

# The options the dispatch accepts, read from service.sh itself.
dispatched_options() {
  sed -n '/^case "\$1" in$/,/^esac$/p' "$TUC_REPO/service.sh" |
    sed -n 's/^  \(-[^)]*\)).*/\1/p' | tr '|' '\n' | tr -d ' '
}

test_help_lists_every_command() {
  new_device 33
  for opt in --help -h; do
    out=$(run_mod service.sh "$opt")
    rc=$?
    assert_eq "$rc" 0 "$opt exit code"
    assert_eq "$(printf '%s\n' "$out" | tail -n 1)" "rc=0" "$opt last line"
    assert_eq "$(printf '%s\n' "$out" | head -n 1)" "Usage: service.sh [command]" "$opt first line"
    for o in $(dispatched_options); do
      printf '%s\n' "$out" | grep -q -e "^  $o[ ,]" -e " $o " -e " $o)" || fail "$opt does not list $o"
    done
  done
  assert_eq "$(dispatched_options | wc -l | tr -d ' ')" 15 "options found in the dispatch"
}

test_unknown_command_prints_the_usage() {
  new_device 33
  out=$(run_mod service.sh --bogus)
  rc=$?
  assert_eq "$rc" 1 "exit code"
  assert_eq "$(printf '%s\n' "$out" | head -n 1)" "unknown command: --bogus" "first line"
  assert_eq "$(printf '%s\n' "$out" | tail -n 1)" "rc=1" "last line"
  printf '%s\n' "$out" | grep -q '^  --status ' || fail "usage not printed"
}
