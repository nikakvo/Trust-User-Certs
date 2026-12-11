#!/bin/sh
# tests/run.sh - dependency-free checks for the module (POSIX sh).
#
#   sh tests/run.sh   syntax and behaviour tests
#
# Scratch goes to $TMPDIR. Device tools are stubs; nothing outside the scratch
# dir is written, nothing is mounted, nothing is detached, and a test signals
# only the child processes it started itself.

TUC_REPO=$(cd "$(dirname "$0")/.." && pwd)

TUC_WORK=$(mktemp -d "${TMPDIR:-/tmp}/tuc-tests.XXXXXX") || exit 1
trap 'rm -rf "$TUC_WORK"' EXIT
export TUC_REPO TUC_WORK

PASS=0
FAILED=0
SKIP=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
ko() { FAILED=$((FAILED + 1)); printf 'FAIL %s\n' "$1"; }
skip() { SKIP=$((SKIP + 1)); printf 'skip %s\n' "$1"; }

cd "$TUC_REPO" || exit 1

# -- Syntax --
for f in action.sh customize.sh post-fs-data.sh service.sh uninstall.sh sh/*.sh \
  META-INF/com/google/android/update-binary tests/*.sh tests/cases/*.sh; do
  [ -f "$f" ] || continue
  if sh -n "$f" 2>"$TUC_WORK/err"; then ok "sh -n $f"; else ko "sh -n $f: $(cat "$TUC_WORK/err")"; fi
done

# Device shells: the root manager and the WebUI may run the module scripts
# under mksh or toybox sh. Checked when one is installed, else one skip each.
MODULE_SH="action.sh customize.sh post-fs-data.sh service.sh uninstall.sh sh/common.sh sh/inject.sh"
if command -v mksh >/dev/null 2>&1; then
  for f in $MODULE_SH; do
    if mksh -n "$f" 2>"$TUC_WORK/err"; then ok "mksh -n $f"; else ko "mksh -n $f: $(cat "$TUC_WORK/err")"; fi
  done
else
  skip "mksh -n (no mksh)"
fi
if command -v toybox >/dev/null 2>&1 && toybox sh -c : >/dev/null 2>&1; then
  for f in $MODULE_SH; do
    if toybox sh -n "$f" 2>"$TUC_WORK/err"; then ok "toybox sh -n $f"; else ko "toybox sh -n $f: $(cat "$TUC_WORK/err")"; fi
  done
else
  skip "toybox sh -n (no toybox sh)"
fi

# -- Behaviour tests --
. "$TUC_REPO/tests/lib.sh"
make_stubs
PATH="$TUC_STUBS:$PATH"
export PATH
. "$TUC_WORK/overrides.sh"

# Safety: every device tool must resolve to a stub before anything runs.
# mksh predefines alias nohup='nohup ', which looks the name up again on PATH;
# its builtin sleep is replaced by the overrides.sh function (as on every
# fake device), which calls the stub.
_safe=1
for t in mount umount nsenter chcon chown restorecon getprop getenforce pgrep pkill setsid nohup sleep cp chmod; do
  _r=$(command -v "$t")
  case "$_r" in
    "alias $t='$t '") _r=$(unalias "$t" 2>/dev/null; command -v "$t") ;;
    sleep) case "$(type sleep)" in *function*) _r="$TUC_STUBS/sleep" ;; esac ;;
  esac
  case "$_r" in
    "$TUC_STUBS/$t") ;;
    *) _safe=0; ko "stub $t does not shadow $(command -v "$t")" ;;
  esac
done

TUC_N=0
if [ "$_safe" = 1 ]; then
  for c in "$TUC_REPO"/tests/cases/*.sh; do
    # shellcheck source=/dev/null
    . "$c"
  done
  for t in $(sed -n 's/^\(test_[a-z0-9_]*\)() *{.*/\1/p' "$TUC_REPO"/tests/cases/*.sh); do
    TUC_N=$((TUC_N + 1))
    TUC_TEST_FAILED=0
    (
      "$t"
      exit "$TUC_TEST_FAILED"
    ) >"$TUC_WORK/out.$TUC_N" 2>&1
    if [ $? -eq 0 ]; then
      ok "$t"
    else
      ko "$t"
      sed 's/^/     /' "$TUC_WORK/out.$TUC_N"
    fi
  done
fi

printf '\n%s passed, %s failed, %s skipped\n' "$PASS" "$FAILED" "$SKIP"
[ "$FAILED" -eq 0 ]
