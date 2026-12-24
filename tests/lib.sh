# tests/lib.sh - helpers for tests/run.sh (POSIX sh: bash --posix and busybox ash).
#
# Every test runs in its own fake device root under $TUC_WORK. The module scripts
# are copied into a fake module dir whose sh/common.sh sources the real one and
# then re-points every absolute device path into the fake root. Device tools
# (getprop, mount, nsenter, chcon, ...) are stubs first on PATH: they only log
# and keep a fake mount table, they never touch the host.

TUC_STUBS="$TUC_WORK/stubs"

# Fixture certificates (made up, no keys):
#   test-ca.pem   CN=TUC Test Root CA, subject_hash_old 49a507ae
#   other-ca.pem  CN=TUC Other CA,     subject_hash_old 6a1c5d49
TEST_HASH=49a507ae
OTHER_HASH=6a1c5d49

# Real tools the stubs forward to, resolved before the stubs go on PATH.
TUC_REAL_CP=$(command -v cp)
TUC_REAL_CHMOD=$(command -v chmod)
TUC_REAL_GREP=$(command -v grep)

make_stubs() {
  mkdir -p "$TUC_STUBS"
  # getprop <name>: values come from the environment of the test.
  cat >"$TUC_STUBS/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  ro.build.version.sdk) printf '%s\n' "${TUC_SDK:-33}" ;;
  sys.boot_completed) printf '%s\n' "${TUC_BOOT_COMPLETED:-1}" ;;
  *) printf '\n' ;;
esac
EOF
  cat >"$TUC_STUBS/getenforce" <<'EOF'
#!/bin/sh
printf '%s\n' "${TUC_ENFORCE:-Enforcing}"
EOF
  # mount: records the call and keeps $TUC_MOUNTS (a /proc/mounts look-alike).
  # A tmpfs mount empties the target (its old files move aside); a bind
  # mount makes the target show the source's files. TUC_MOUNT_FAIL=all fails
  # every mount, =bind every bind, =mode every mount with -o mode=...
  # TUC_MOUNT_PROPAGATE=<mountinfo files> adds each new mount to those files.
  cat >"$TUC_STUBS/mount" <<'EOF'
#!/bin/sh
printf 'mount %s\n' "$*" >>"$TUC_CALLS"
[ "${TUC_MOUNT_FAIL:-}" = all ] && exit 1
src="" dst="" kind="" opt=""
while [ $# -gt 0 ]; do
  case "$1" in
    -t) kind="$2"; shift 2 ;;
    -o) case "$2" in bind) kind=bind ;; mode=*) opt=mode ;; esac; shift 2 ;;
    --bind) kind=bind; shift ;;
    *) if [ -z "$src" ]; then src="$1"; else dst="$1"; fi; shift ;;
  esac
done
[ -d "$dst" ] || exit 1
[ "${TUC_MOUNT_FAIL:-}" = bind ] && [ "$kind" = bind ] && exit 1
[ "${TUC_MOUNT_FAIL:-}" = mode ] && [ "$opt" = mode ] && exit 1
# Each mount gets an id never used before on this device: umount finds the
# mount and what it hid by that id, so a reused one would drop two mounts.
n=$(cat "$TUC_ROOT/.mount_seq" 2>/dev/null)
n=${n:-0}
echo $((n + 1)) >"$TUC_ROOT/.mount_seq"
mkdir -p "$TUC_ROOT/.under/$n"
for f in "$dst"/* "$dst"/.[!.]*; do [ -e "$f" ] && mv "$f" "$TUC_ROOT/.under/$n/"; done
if [ "$kind" = bind ]; then
  for f in "$src"/*; do [ -e "$f" ] && "$TUC_REAL_CP" -p "$f" "$dst/"; done
fi
printf '%s %s %s rw 0 0 #%s\n' "$kind" "$dst" "$kind" "$n" >>"$TUC_MOUNTS"
# shared propagation: the mount shows in these fake namespaces too
for f in ${TUC_MOUNT_PROPAGATE:-}; do
  printf '1 1 0:1 / %s rw - %s %s rw\n' "$dst" "$kind" "$kind" >>"$f"
done
exit 0
EOF
  # umount [-l] <dir>: pops the last mount on <dir> and restores what it hid.
  cat >"$TUC_STUBS/umount" <<'EOF'
#!/bin/sh
printf 'umount %s\n' "$*" >>"$TUC_CALLS"
[ "$1" = -l ] && shift
line=$(grep " $1 " "$TUC_MOUNTS" | tail -n 1)
[ -n "$line" ] || exit 1
n=${line##*#}
grep -v "#$n\$" "$TUC_MOUNTS" >"$TUC_MOUNTS.n"; mv "$TUC_MOUNTS.n" "$TUC_MOUNTS"
for f in "$1"/* "$1"/.[!.]*; do [ -e "$f" ] && rm -rf "$f"; done
for f in "$TUC_ROOT/.under/$n"/* "$TUC_ROOT/.under/$n"/.[!.]*; do [ -e "$f" ] && mv "$f" "$1/"; done
exit 0
EOF
  # Tools that must never act on the host: log and succeed.
  # nsenter --mount=<fake proc>/<pid>/ns/mnt -- <command>: logs, then runs
  # <command> "in" that fake namespace: its mountinfo file stands for
  # /proc/self/mountinfo and the mount / umount found first on PATH act on
  # that file only (stubs in $TUC_STUBS/ns). A module script given as
  # /system/bin/sh -c <script> runs for real with the sh on PATH.
  cat >"$TUC_STUBS/nsenter" <<'EOF'
#!/bin/sh
printf 'nsenter %s\n' "$*" >>"$TUC_CALLS"
ns=""
case "$1" in --mount=*) ns=${1#--mount=}; ns=${ns%/ns/mnt} ;; esac
shift
[ "$1" = -- ] && shift
[ -n "$ns" ] && [ -d "$ns" ] || exit 0
TUC_NS_MI="$ns/mountinfo"
PATH="${0%/*}/ns:$PATH"
export TUC_NS_MI PATH
case "$1" in
  umount | mount) exec "$@" ;;
  /system/bin/sh)
    [ "$2" = -c ] || exit 1
    s=$(printf '%s\n' "$3" | sed "s|/proc/self/mountinfo|\"\$TUC_NS_MI\"|g")
    shift 3
    exec sh -c "$s" "$@"
    ;;
esac
exit 1
EOF
  mkdir -p "$TUC_STUBS/ns"
  # mount --bind <src> <dst> inside a fake namespace: one more mount on <dst>.
  cat >"$TUC_STUBS/ns/mount" <<'EOF'
#!/bin/sh
printf 'ns-mount %s\n' "$*" >>"$TUC_CALLS"
[ "$1" = --bind ] || [ "$1 $2" = "-o bind" ] || exit 1
[ "$1" = --bind ] && shift || shift 2
[ -d "$1" ] && [ -d "$2" ] || exit 1
printf '1 1 0:1 / %s rw - tmpfs tmpfs rw\n' "$2" >>"$TUC_NS_MI"
EOF
  # umount [-l] <dir> inside a fake namespace: like the kernel, only the top
  # mount on <dir> goes; none there is an error.
  cat >"$TUC_STUBS/ns/umount" <<'EOF'
#!/bin/sh
printf 'ns-umount %s\n' "$*" >>"$TUC_CALLS"
[ "$1" = -l ] && shift
n=$("$TUC_REAL_GREP" -n -F " $1 " "$TUC_NS_MI" 2>/dev/null | tail -n 1)
[ -n "$n" ] || exit 1
sed "${n%%:*}d" "$TUC_NS_MI" >"$TUC_NS_MI.n"; cat "$TUC_NS_MI.n" >"$TUC_NS_MI"; rm -f "$TUC_NS_MI.n"
EOF
  "$TUC_REAL_CHMOD" 755 "$TUC_STUBS/ns/mount" "$TUC_STUBS/ns/umount"
  for t in chcon chown restorecon pgrep pkill; do
    printf '#!/bin/sh\nprintf "%s %%s\\n" "$*" >>"$TUC_CALLS"\nexit 0\n' "$t" >"$TUC_STUBS/$t"
  done
  # No process is ever detached from a test.
  for t in setsid nohup; do
    printf '#!/bin/sh\nprintf "%s %%s\\n" "$*" >>"$TUC_CALLS"\nexit 1\n' "$t" >"$TUC_STUBS/$t"
  done
  # sleep returns at once: waits and settle delays cost nothing. Each call is
  # logged once a fake device exists.
  printf '#!/bin/sh\n[ -n "${TUC_CALLS:-}" ] && printf "sleep %%s\\n" "$*" >>"$TUC_CALLS"\nexit 0\n' >"$TUC_STUBS/sleep"
  # mksh has a builtin sleep that no PATH entry can shadow; a function can.
  # Sourced by tests/run.sh and by the fake common.sh of every device.
  printf 'sleep() { "%s/sleep" "$@"; }\n' "$TUC_STUBS" >"$TUC_WORK/overrides.sh"
  # cp: forwards to the real cp. TUC_CP_FAIL_DEST=<substring> makes a copy whose
  # destination (last argument) contains it fail - after copying only the
  # first source when TUC_CP_FAIL_MODE=partial (a full disk), or after creating
  # every destination file empty when TUC_CP_FAIL_MODE=empty (no data blocks),
  # or cut to half its size when TUC_CP_FAIL_MODE=truncate.
  # TUC_CP_FAIL_SRC=<substring> fails a copy from a source that contains it.
  cat >"$TUC_STUBS/cp" <<'EOF'
#!/bin/sh
last=""; for a in "$@"; do last="$a"; done
if [ -n "${TUC_CP_FAIL_SRC:-}" ]; then
  for a in "$@"; do
    [ "$a" = "$last" ] && break
    case "$a" in *"$TUC_CP_FAIL_SRC"*) exit 1 ;; esac
  done
fi
if [ -n "${TUC_CP_FAIL_DEST:-}" ]; then
  case "$last" in
    *"$TUC_CP_FAIL_DEST"*)
      if [ "${TUC_CP_FAIL_MODE:-}" = empty ]; then
        for a in "$@"; do
          case "$a" in -*) continue ;; esac
          [ "$a" = "$last" ] && break
          [ -f "$a" ] && : >"$last/${a##*/}"
        done
      fi
      if [ "${TUC_CP_FAIL_MODE:-}" = truncate ]; then
        for a in "$@"; do
          case "$a" in -*) continue ;; esac
          [ "$a" = "$last" ] && break
          [ -f "$a" ] && head -c $(($(wc -c <"$a") / 2)) "$a" >"$last/${a##*/}"
        done
      fi
      if [ "${TUC_CP_FAIL_MODE:-}" = partial ]; then
        for a in "$@"; do
          case "$a" in -*) continue ;; esac
          [ -f "$a" ] && { "$TUC_REAL_CP" -f "$a" "$last"; break; }
        done
      fi
      exit 1
      ;;
  esac
fi
exec "$TUC_REAL_CP" "$@"
EOF
  # grep: forwards to the real grep; TUC_GREP_FAIL=<substring> makes a grep
  # on a file whose name contains it fail with status 2 (a read error).
  cat >"$TUC_STUBS/grep" <<'EOF'
#!/bin/sh
if [ -n "${TUC_GREP_FAIL:-}" ]; then
  for a in "$@"; do
    case "$a" in *"$TUC_GREP_FAIL"*) [ -f "$a" ] && exit 2 ;; esac
  done
fi
exec "$TUC_REAL_GREP" "$@"
EOF
  # chmod: forwards to the real chmod and records each call.
  cat >"$TUC_STUBS/chmod" <<'EOF'
#!/bin/sh
printf 'chmod %s\n' "$*" >>"$TUC_CALLS"
exec "$TUC_REAL_CHMOD" "$@"
EOF
  for f in "$TUC_STUBS"/*; do "$TUC_REAL_CHMOD" 755 "$f"; done
}

# new_device [sdk] - fresh fake root, fake module dir and fake stock store.
new_device() {
  TUC_ROOT="$TUC_WORK/dev.$TUC_N"
  rm -rf "$TUC_ROOT"
  mkdir -p "$TUC_ROOT/data/adb/modules/trust-user-certs/sh" \
    "$TUC_ROOT/data/misc/user/0" \
    "$TUC_ROOT/system/etc/security/cacerts" \
    "$TUC_ROOT/apex/com.android.conscrypt/cacerts" \
    "$TUC_ROOT/mnt" \
    "$TUC_ROOT/proc"
  TUC_MOD="$TUC_ROOT/data/adb/modules/trust-user-certs"
  TUC_MOUNTS="$TUC_ROOT/mounts"
  TUC_CALLS="$TUC_ROOT/calls"
  : >"$TUC_MOUNTS"
  : >"$TUC_CALLS"
  TUC_SDK="${1:-33}"
  export TUC_ROOT TUC_MOUNTS TUC_CALLS TUC_SDK TUC_REAL_CP TUC_REAL_CHMOD TUC_REAL_GREP
  unset TUC_CP_FAIL_DEST TUC_CP_FAIL_MODE TUC_CP_FAIL_SRC TUC_GREP_FAIL TUC_MOUNT_FAIL TUC_MOUNT_PROPAGATE TUC_BOOT_COMPLETED
  "$TUC_REAL_CP" "$TUC_REPO/post-fs-data.sh" "$TUC_REPO/service.sh" "$TUC_REPO/module.prop" "$TUC_MOD/"
  "$TUC_REAL_CP" "$TUC_REPO/sh/inject.sh" "$TUC_MOD/sh/"
  cat >"$TUC_MOD/sh/common.sh" <<EOF
. "$TUC_REPO/sh/common.sh"
R="$TUC_ROOT"
DATA_DIR="\$R/data/adb/\$MODULE_ID"
CONFIG_FILE="\$DATA_DIR/config"
STATS_FILE="\$DATA_DIR/stats"
FAIL_FILE="\$DATA_DIR/boot_fail_count"
BLOCK_MARKER="\$DATA_DIR/blocked"
LOG_DIR="\$DATA_DIR/logs"
LOG_FILE="\$LOG_DIR/service.log"
LOCK_DIR="\$DATA_DIR/locks"
STATS_LOCK="\$LOCK_DIR/stats.lock"
CONFIG_LOCK="\$LOCK_DIR/config.lock"
SYNC_LOCK="\$LOCK_DIR/sync.lock"
WATCH_LOCK="\$LOCK_DIR/watch.lock"
WATCH_PID_FILE="\$DATA_DIR/watcher.pid"
INOTIFYD_PID_FILE="\$DATA_DIR/inotifyd.pid"
WATCH_FIFO="\$DATA_DIR/watch.fifo"
WATCH_ERR_FILE="\$DATA_DIR/inotifyd.err"
EXCLUDE_HASH_FILE="\$DATA_DIR/exclude_hashes"
EXCLUDE_SUBJ_FILE="\$DATA_DIR/exclude_subjects"
CERT_STAGE="\$DATA_DIR/cert_stage"
BASE_CERT_DIR="\$DATA_DIR/base_certs"
SYNC_STATE_FILE="\$DATA_DIR/last_sync_state"
CUSTOM_CERT_DIR="\$DATA_DIR/certs"
LEGACY_CUSTOM_CERT_DIR="\$R/data/local/tmp/cert"
USER_CERT_DIR="\$R/data/misc/user/0/cacerts-added"
USER_CERT_PARENT="\${USER_CERT_DIR%/*}"
SYSTEM_CERT_DIR="\$R/system/etc/security/cacerts"
APEX_CONSCRYPT_DIR="\$R/apex/com.android.conscrypt/cacerts"
TEMP_MOUNT="\$R/mnt/tuc_stage"
PROC_DIR="\$R/proc"
is_mounted() { grep -q " \$1 " "\$TUC_MOUNTS" 2>/dev/null; }
. "$TUC_WORK/overrides.sh"
# Test-only overrides of common.sh functions for scripts run with run_mod.
[ -f "\$R/hooks.sh" ] && . "\$R/hooks.sh"
EOF
  TUC_DATA="$TUC_ROOT/data/adb/trust-user-certs"
  TUC_USER="$TUC_ROOT/data/misc/user/0/cacerts-added"
  TUC_SYS="$TUC_ROOT/system/etc/security/cacerts"
  TUC_APEX="$TUC_ROOT/apex/com.android.conscrypt/cacerts"
  TUC_LOG="$TUC_DATA/logs/service.log"
  # A made-up stock store: three system certificates.
  for s in 0000000a 0000000b 0000000c; do
    printf 'stock %s\n' "$s" >"$TUC_SYS/$s.0"
    printf 'stock %s\n' "$s" >"$TUC_APEX/$s.0"
  done
  mkdir -p "$TUC_DATA"
  printf 'LIVE_SYNC=0\nLOG_LEVEL=2\n' >"$TUC_DATA/config"
}

# run_mod <script> [args...] - runs a module script from the fake module dir.
run_mod() {
  _rm_s="$1"
  shift
  sh "$TUC_MOD/$_rm_s" "$@"
}

# in_mod <shell code> - runs code with common.sh + inject.sh of the fake module.
in_mod() {
  sh -c ". \"$TUC_MOD/sh/common.sh\"; . \"$TUC_MOD/sh/inject.sh\"; $1"
}

user_cert() { # user_cert <fixture> <name>
  mkdir -p "$TUC_USER"
  "$TUC_REAL_CP" "$TUC_REPO/tests/fixtures/$1" "$TUC_USER/$2"
}

stat_of() { sed -n "s/^$1=//p" "$TUC_DATA/stats" 2>/dev/null | tail -n 1; }

# -- assertions --
fail() {
  printf '    FAIL: %s\n' "$*"
  TUC_TEST_FAILED=1
  return 1
}
assert_eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }
assert_file() { [ -f "$1" ] || fail "$2: missing file ${1#"$TUC_ROOT"}"; }
assert_no_file() { [ ! -e "$1" ] || fail "$2: unexpected file ${1#"$TUC_ROOT"}"; }
assert_grep() { grep -q -- "$1" "$2" 2>/dev/null || fail "$3: '$1' not found in ${2##*/}"; }
assert_no_grep() { ! grep -q -- "$1" "$2" 2>/dev/null || fail "$3: '$1' found in ${2##*/}"; }
count() { _c=0; for _f in "$1"/*; do [ -f "$_f" ] && _c=$((_c + 1)); done; printf '%s' "$_c"; }
