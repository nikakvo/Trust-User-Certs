#!/system/bin/sh
# shellcheck shell=ash disable=SC3043
#
# common.sh - paths, logging, locking, config/stats and permission helpers.
# Sourced by post-fs-data.sh, service.sh and sh/inject.sh.
#
# Strictly POSIX sh: no `local` outside functions, no bashisms, no `expr`.

MODULE_ID="trust-user-certs"
MODDIR="${MODDIR:-/data/adb/modules/$MODULE_ID}"

# ── Paths ─────────────────────────────────────────────────────────────────────
DATA_DIR="/data/adb/$MODULE_ID"
CONFIG_FILE="$DATA_DIR/config"
STATS_FILE="$DATA_DIR/stats"
FAIL_FILE="$DATA_DIR/boot_fail_count"
# Written by post-fs-data.sh when the bootloop guard blocks a boot.
BLOCK_MARKER="$DATA_DIR/blocked"
LOG_DIR="$DATA_DIR/logs"
LOG_FILE="$LOG_DIR/service.log"
LOCK_DIR="$DATA_DIR/locks"
STATS_LOCK="$LOCK_DIR/stats.lock"
CONFIG_LOCK="$LOCK_DIR/config.lock"
SYNC_LOCK="$LOCK_DIR/sync.lock"
# Held by a watcher start from its running check to its pid file write, and
# by --watch-stop from its pid file read to its runtime clear.
WATCH_LOCK="$LOCK_DIR/watch.lock"
WATCH_PID_FILE="$DATA_DIR/watcher.pid"
# Live Sync runtime files (removed at every boot, never trusted across one).
INOTIFYD_PID_FILE="$DATA_DIR/inotifyd.pid"
WATCH_FIFO="$DATA_DIR/watch.fifo"
WATCH_ERR_FILE="$DATA_DIR/inotifyd.err"

EXCLUDE_HASH_FILE="$DATA_DIR/exclude_hashes"
EXCLUDE_SUBJ_FILE="$DATA_DIR/exclude_subjects"

CERT_STAGE="$DATA_DIR/cert_stage"
BASE_CERT_DIR="$DATA_DIR/base_certs"
# Fingerprint of the user/custom certificates the trust store was last built
# from (stage_certs, verify_inject). Missing: the last build did not succeed.
SYNC_STATE_FILE="$DATA_DIR/last_sync_state"

# Root-only drop-in dir for manually added certificates.
CUSTOM_CERT_DIR="$DATA_DIR/certs"
# Pre-v3 location - writable by any adb shell: never imported, only reported
# (migrate_legacy) and left alone, also by uninstall.sh.
LEGACY_CUSTOM_CERT_DIR="/data/local/tmp/cert"

USER_CERT_DIR="/data/misc/user/0/cacerts-added"
# Parent of USER_CERT_DIR, created by Android for every user. Watched so the
# watcher notices cacerts-added appearing (first certificate ever) or going.
USER_CERT_PARENT="${USER_CERT_DIR%/*}"
SYSTEM_CERT_DIR="/system/etc/security/cacerts"
APEX_CONSCRYPT_DIR="/apex/com.android.conscrypt/cacerts"

TEMP_MOUNT="/mnt/tuc_stage"
# The process tree read for the zygote / app namespaces (tests point it elsewhere).
PROC_DIR="/proc"

CR=$(printf '\r')

# ── Tunables ──────────────────────────────────────────────────────────────────
FAIL_LIMIT=3
LOG_MAX_BYTES=262144
LOG_KEEP_LINES=300
SETTLE_SECONDS=15

# Live Sync. Measured on HyperOS 3 / Android 16: KeyChain writes a certificate
# in place (n c w e, ~50 ms) and removes one with c w d (~70 ms).
WATCH_MASK="nwdmyDM"     # cert dirs: create, close_write, delete, moves, self
WATCH_PARENT_MASK="nydm" # parent: cacerts-added created / deleted / moved
WATCH_DEBOUNCE=2         # s of quiet after the last event before syncing
WATCH_MAX_DELAY=10       # s - sync anyway if events never stop
WATCH_TICK=60            # s - idle wake-up to health-check inotifyd
WATCH_RESTART_MAX=5      # unexpected inotifyd deaths allowed ...
WATCH_RESTART_WINDOW=600 # ... within this many seconds, then poll mode
POLL_INTERVAL=30         # s between poll-mode fingerprints

# ── SDK (never leave this unset - every branch below depends on it) ───────────
SDK="$(getprop ro.build.version.sdk 2>/dev/null)"
case "$SDK" in
  '' | *[!0-9]*) SDK=0 ;;
esac

# ── External tools ────────────────────────────────────────────────────────────
# Nothing here may be assumed to exist. Android ships toybox, but which applets
# are built in varies by ROM, and a WebUI shell does not always inherit the PATH
# that post-fs-data runs with. Every risky tool is resolved once, with a busybox
# fallback and, where possible, a pure-shell implementation on top of that.

BUSYBOX=""
for _bb_cand in \
  /data/adb/magisk/busybox \
  /data/adb/ksu/bin/busybox \
  /data/adb/ap/bin/busybox \
  /data/adb/modules/busybox-ndk/system/bin/busybox \
  /system/bin/busybox \
  /system/xbin/busybox; do
  [ -x "$_bb_cand" ] || continue
  "$_bb_cand" echo >/dev/null 2>&1 || continue
  BUSYBOX="$_bb_cand"
  break
done
unset _bb_cand

_BB_APPLETS=""
[ -n "$BUSYBOX" ] && _BB_APPLETS=$("$BUSYBOX" --list 2>/dev/null)

has_applet() {
  [ -n "$_BB_APPLETS" ] || return 1
  printf '%s\n' "$_BB_APPLETS" | grep -qx "$1"
}

# resolve_cmd <name> - prints a runnable command prefix, or nothing if the tool
# is unavailable in any form. Intentionally unquoted at the call site so
# "busybox nsenter" splits into two words.
resolve_cmd() {
  if command -v "$1" >/dev/null 2>&1; then
    printf '%s' "$1"
    return 0
  fi
  if [ -n "$BUSYBOX" ] && has_applet "$1"; then
    printf '%s %s' "$BUSYBOX" "$1"
    return 0
  fi
  return 1
}

CMD_NSENTER=$(resolve_cmd nsenter)
CMD_SETSID=$(resolve_cmd setsid)
CMD_NOHUP=$(resolve_cmd nohup)
CMD_PGREP=$(resolve_cmd pgrep)
CMD_PKILL=$(resolve_cmd pkill)
CMD_STAT=$(resolve_cmd stat)
CMD_BASE64=$(resolve_cmd base64)
CMD_MKFIFO=$(resolve_cmd mkfifo)
CMD_OD=$(resolve_cmd od)
CMD_AWK=$(resolve_cmd awk)
CMD_MD5SUM=$(resolve_cmd md5sum)

# cert_name_hash <file> - prints the OpenSSL subject_hash_old of a PEM or DER
# certificate (the <hash> Android expects in the file name <hash>.<n>): the
# first 4 bytes of MD5 over the DER subject, little-endian. Prints nothing and
# returns 1 if the file is not a certificate or a tool is missing.
cert_name_hash() {
  [ -n "$CMD_OD" ] && [ -n "$CMD_AWK" ] && [ -n "$CMD_MD5SUM" ] || return 1
  [ -f "$1" ] || return 1
  if grep -q -- '-----BEGIN' "$1" 2>/dev/null; then
    [ -n "$CMD_BASE64" ] || return 1
    _ch_esc=$(sed -n '/-----BEGIN/,/-----END/p' "$1" 2>/dev/null | grep -v -- '-----' |
      tr -d '\r' | $CMD_BASE64 -d 2>/dev/null | $CMD_OD -An -v -tx1 2>/dev/null | _cert_subject_esc)
  else
    _ch_esc=$($CMD_OD -An -v -tx1 "$1" 2>/dev/null | _cert_subject_esc)
  fi
  [ -n "$_ch_esc" ] || {
    unset _ch_esc
    return 1
  }
  # shellcheck disable=SC2059 # the format is a string of \ooo escapes only
  _ch_md5=$(printf "$_ch_esc" | $CMD_MD5SUM 2>/dev/null)
  _ch_md5="${_ch_md5%% *}"
  unset _ch_esc
  case "$_ch_md5" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
    *)
      unset _ch_md5
      return 1
      ;;
  esac
  _ch_h=$(printf '%.8s' "$_ch_md5")
  unset _ch_md5
  # Reverse the byte order of the first 4 bytes.
  _ch_b4=${_ch_h#??????}
  _ch_b3=${_ch_h#????}
  _ch_b3=${_ch_b3%??}
  _ch_b2=${_ch_h#??}
  _ch_b2=${_ch_b2%????}
  _ch_b1=${_ch_h%??????}
  printf '%s%s%s%s\n' "$_ch_b4" "$_ch_b3" "$_ch_b2" "$_ch_b1"
  unset _ch_h _ch_b1 _ch_b2 _ch_b3 _ch_b4
  return 0
}

# cert_name_ok <file> - true if Android can find the certificate by its file
# name: <subject_hash_old>.<n>. If the hash cannot be computed (a tool is
# missing), only the shape of the name is checked.
cert_name_ok() {
  _cn_base="${1##*/}"
  case "$_cn_base" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f].*) ;;
    *)
      unset _cn_base
      return 1
      ;;
  esac
  case "${_cn_base#*.}" in
    '' | *[!0-9]*)
      unset _cn_base
      return 1
      ;;
  esac
  _cn_hash=$(cert_name_hash "$1") || {
    unset _cn_base _cn_hash
    return 0
  }
  [ "${_cn_base%%.*}" = "$_cn_hash" ]
  _cn_rc=$?
  unset _cn_base _cn_hash
  return "$_cn_rc"
}

# cert_gap <file> <store> - Android looks for <hash>.0, .1, .2 ... and stops at
# the first number that is not in the store. True if it stops before this
# file's own number; prints the number the file needs. An empty file counts as
# present (see user_mark). ".01" is a gap too: Android asks for ".1".
cert_gap() {
  _cg_b="${1##*/}"
  _cg_n="${_cg_b##*.}"
  _cg_i=0
  case "$_cg_n" in
    '' | *[!0-9]*) _cg_i=$_cg_n ;; # no number at all: cert_name_ok's business
  esac
  while [ "$_cg_i" != "$_cg_n" ]; do
    if [ ! -f "$2/${_cg_b%.*}.$_cg_i" ]; then
      printf '%s\n' "$_cg_i"
      unset _cg_b _cg_n _cg_i
      return 0
    fi
    _cg_i=$((_cg_i + 1))
  done
  unset _cg_b _cg_n _cg_i
  return 1
}

# user_mark <file> - an empty file in Android's user dir is no certificate:
# Android empties a removed <hash>.0 while a <hash>.1 exists, so that the
# lookup by number still reaches the .1.
user_mark() { [ "${1%/*}" = "$USER_CERT_DIR" ] && [ -f "$1" ] && [ ! -s "$1" ]; }

# Reads `od -tx1` output of a DER certificate and prints its subject
# (the whole DER element) as printf \ooo escapes, or nothing.
_cert_subject_esc() {
  $CMD_AWK '
    BEGIN { for (i = 0; i < 256; i++) H[sprintf("%02x", i)] = i; n = 0 }
    { for (i = 1; i <= NF; i++) B[n++] = H[$i] }
    function hdr(p,   l, k, j) {
      if (p + 1 >= n) { BAD = 1; return }
      l = B[p + 1]
      if (l < 128) { L = l; C = p + 2; return }
      k = l - 128
      if (k < 1 || k > 4) { BAD = 1; return }
      L = 0
      for (j = 0; j < k; j++) L = L * 256 + B[p + 2 + j]
      C = p + 2 + k
    }
    END {
      BAD = 0
      if (n < 16 || B[0] != 48) exit
      hdr(0); if (BAD) exit
      p = C
      if (B[p] != 48) exit
      hdr(p); if (BAD) exit
      q = C
      if (B[q] == 160) { hdr(q); if (BAD) exit; q = C + L }
      # serial, signature algorithm, issuer, validity
      for (s = 0; s < 4; s++) { hdr(q); if (BAD) exit; q = C + L }
      if (B[q] != 48) exit
      hdr(q); if (BAD) exit
      e = C + L
      if (e > n) exit
      out = ""
      for (i = q; i < e; i++) out = out sprintf("\\%03o", B[i])
      print out
    }'
}

log_tools() {
  log_debug "busybox: ${BUSYBOX:-none}"
  log_debug "tools: nsenter=${CMD_NSENTER:-MISSING} setsid=${CMD_SETSID:-none} nohup=${CMD_NOHUP:-none} pgrep=${CMD_PGREP:-none} stat=${CMD_STAT:-none} base64=${CMD_BASE64:-none} mkfifo=${CMD_MKFIFO:-none}"
  if has_applet inotifyd; then log_debug "busybox inotifyd: yes"; else log_debug "busybox inotifyd: no"; fi
  [ -n "$CMD_NSENTER" ] || log_warn "nsenter is unavailable - certificates cannot be pushed into the zygote mount namespace, so apps started before the inject may not see them until a reboot"
  return 0
}

# ── Pure-shell replacements for tools that may be missing ────────────────────
# zygote_pids - the app zygotes: processes whose argv0 is exactly zygote or
# zygote64. Not by name: on HyperOS zygote64's comm is "main", and a pgrep for
# "zygote" finds only webview_zygote and per-app zygotes there. One grep over
# all command lines, then the few candidates are checked exactly.
# A process zygote64 has just forked still has its command line and is listed
# too, for a moment.
zygote_pids() { argv0_pids zygote zygote64; }

# argv0_pids <name>... - the processes whose argv0 is exactly one of the names.
argv0_pids() {
  _zp_e=""
  for _zp_a in "$@"; do _zp_e="$_zp_e -e ^$_zp_a"; done
  # shellcheck disable=SC2086 # one -e per name
  for _zp_f in $(grep -l -s $_zp_e "$PROC_DIR"/[0-9]*/cmdline 2>/dev/null); do
    _zp_a=$(tr '\000' '\n' <"$_zp_f" 2>/dev/null | head -n 1)
    [ -n "$_zp_a" ] || continue
    case " $* " in
      *" $_zp_a "*)
        _zp_p="${_zp_f%/cmdline}"
        printf '%s\n' "${_zp_p##*/}"
        ;;
    esac
  done
  unset _zp_e _zp_f _zp_a _zp_p
  return 0
}

# ns_pids - one pid for every mount namespace that must see the overlay:
# init's, the zygotes' and those of the processes they forked (apps started
# before an inject keep their own). usap processes share zygote's namespace,
# so the list is reduced to one pid per namespace: a bind made once per pid
# stacked four mounts in zygote64's.
ns_pids() {
  # shellcheck disable=SC2046 # the pid list is split on purpose
  ns_unique $(ns_pids_all)
}

# ns_pids_all - init, the zygotes and every process they forked. The parent
# pid is the field after the comm in /proc/<pid>/stat; read is a builtin, so
# this forks nothing per pid.
ns_pids_all() {
  _np_z=" $(zygote_pids | tr '\n' ' ') "
  printf '1\n'
  for _np_p in $_np_z; do printf '%s\n' "$_np_p"; done
  case "$_np_z" in
    *[0-9]*) ;;
    *)
      unset _np_z _np_p
      return 0
      ;;
  esac
  # One cat and one awk for all of /proc: the shell loop below took 3 s in
  # mksh (the WebUI's shell). A stat line starts with the pid; the comm in
  # parentheses can hold spaces, so the fields are taken after its ")".
  # cat goes on past a process that exited meanwhile.
  if [ -n "$CMD_AWK" ]; then
    cat "$PROC_DIR"/[0-9]*/stat 2>/dev/null | $CMD_AWK -v z="$_np_z" '
      { s = $0; sub(/^.*\) /, "", s); split(s, f, " ")
        if (index(z, " " f[2] " ")) print $1 }'
    unset _np_z _np_p
    return 0
  fi
  for _np_d in "$PROC_DIR"/[0-9]*; do
    { read -r _np_s <"$_np_d/stat"; } 2>/dev/null || continue
    _np_s="${_np_s##*) }"
    _np_s="${_np_s#* }"
    _np_s="${_np_s%% *}"
    case "$_np_z" in
      *" $_np_s "*) printf '%s\n' "${_np_d##*/}" ;;
    esac
  done
  unset _np_z _np_p _np_d _np_s
  return 0
}

# ns_unique <pid>... - the first given pid of each mount namespace, order
# kept. One ls -l reads every /proc/<pid>/ns/mnt link (mnt:[inode]); a pid
# that is gone has no line and is dropped. Without any answer from ls the
# pids are returned as given.
ns_unique() {
  _nq_f=""
  for _nq_p in "$@"; do _nq_f="$_nq_f $PROC_DIR/$_nq_p/ns/mnt"; done
  [ -n "$_nq_f" ] || return 0
  # shellcheck disable=SC2086 # the list is split on purpose
  _nq_l=$(ls -l $_nq_f 2>/dev/null)
  if [ -z "$_nq_l" ]; then
    printf '%s\n' "$@"
    unset _nq_f _nq_p _nq_l
    return 0
  fi
  # One awk: matching the pids against the ls text in the shell took 20 s in
  # mksh. Fields of a link line: ... <path> -> mnt:[inode]. ls sorts by name,
  # so the given order (init, the zygotes first) is kept from the argument
  # list: a usap pid as the namespace's representative may soon leave it.
  if [ -n "$CMD_AWK" ]; then
    printf '%s\n' "$_nq_l" | $CMD_AWK -v want="$*" '
      NF >= 3 && $(NF - 1) == "->" {
        p = $(NF - 2); sub(/\/ns\/mnt$/, "", p); sub(/.*\//, "", p); ino[p] = $NF }
      END { n = split(want, w, " ")
        for (i = 1; i <= n; i++) {
          p = w[i]
          if (!(p in ino) || (ino[p] in seen)) continue
          seen[ino[p]] = 1; print p } }'
    unset _nq_f _nq_p _nq_l
    return 0
  fi
  _nq_nl='
'
  _nq_seen=" "
  for _nq_p in "$@"; do
    case "$_nq_l" in
      *" $PROC_DIR/$_nq_p/ns/mnt -> "*) ;;
      *) continue ;;
    esac
    _nq_t="${_nq_l#*" $PROC_DIR/$_nq_p/ns/mnt -> "}"
    _nq_t="${_nq_t%%"$_nq_nl"*}"
    case "$_nq_seen" in
      *" $_nq_t "*) ;;
      *)
        _nq_seen="$_nq_seen$_nq_t "
        printf '%s\n' "$_nq_p"
        ;;
    esac
  done
  unset _nq_f _nq_p _nq_l _nq_nl _nq_seen _nq_t
  return 0
}

# Namespace work runs NS_JOBS jobs at a time: each job is a few execs and
# one by one ~130 namespaces took ~20 s on the phone.
NS_JOBS=8

# ns_run <result file> <pids> <command> [args] - runs "<command> <pid> [args]"
# for each pid, NS_JOBS at a time, and writes "<pid> <rc>" lines to the file.
# It waits only for its own jobs: the watcher's inotifyd is a child of the
# same shell and never ends.
ns_run() {
  _nr_out="$1"
  _nr_pids="$2"
  shift 2
  mkdir -p "${_nr_out%/*}" 2>/dev/null
  : >"$_nr_out"
  _nr_jobs=""
  _nr_n=0
  for _nr_p in $_nr_pids; do
    (
      _nr_c="$1"
      shift
      "$_nr_c" "$_nr_p" "$@"
      printf '%s %s\n' "$_nr_p" "$?" >>"$_nr_out"
    ) &
    _nr_jobs="$_nr_jobs $!"
    _nr_n=$((_nr_n + 1))
    if [ "$_nr_n" -ge "$NS_JOBS" ]; then
      # shellcheck disable=SC2086 # the pid list is split on purpose
      wait $_nr_jobs
      _nr_jobs=""
      _nr_n=0
    fi
  done
  # shellcheck disable=SC2086
  [ -n "$_nr_jobs" ] && wait $_nr_jobs
  unset _nr_out _nr_pids _nr_jobs _nr_n _nr_p
  return 0
}

# ns_has_mount <pid> <dir> - <dir> is a mount point in that process's namespace.
ns_has_mount() { grep -q " $2 " "$PROC_DIR/$1/mountinfo" 2>/dev/null; }

# pids_with_stacked_mount <dir> <pid>... - those with more than one mount on
# <dir>: one grep -c over all their mountinfo files.
pids_with_stacked_mount() {
  _ps_d="$1"
  shift
  _ps_files=""
  for _ps_p in "$@"; do _ps_files="$_ps_files $PROC_DIR/$_ps_p/mountinfo"; done
  if [ -n "$_ps_files" ]; then
    # shellcheck disable=SC2086 # the list is split on purpose
    grep -c -s -F -e " $_ps_d " $_ps_files /dev/null 2>/dev/null |
      while IFS= read -r _ps_l; do
        [ "${_ps_l##*:}" -gt 1 ] 2>/dev/null || continue
        _ps_l="${_ps_l%:*}"
        _ps_l="${_ps_l%/mountinfo}"
        printf '%s\n' "${_ps_l##*/}"
      done
  fi
  unset _ps_d _ps_files _ps_p
  return 0
}

# pids_with_mount <dir> <pid>... - those of the pids with <dir> as a mount
# point: one grep for all of them (a grep per pid cost seconds with ~130 apps).
pids_with_mount() {
  _pm_d="$1"
  shift
  _pm_files=""
  for _pm_p in "$@"; do _pm_files="$_pm_files $PROC_DIR/$_pm_p/mountinfo"; done
  if [ -n "$_pm_files" ]; then
    # shellcheck disable=SC2086 # the list is split on purpose
    for _pm_f in $(grep -l -s -F -e " $_pm_d " $_pm_files 2>/dev/null); do
      _pm_f="${_pm_f%/mountinfo}"
      printf '%s\n' "${_pm_f##*/}"
    done
  fi
  unset _pm_d _pm_files _pm_p _pm_f
  return 0
}

# kill_children <ppid> [signal] - pkill -P, or /proc/<pid>/stat parsed by hand.
kill_children() {
  _kc_ppid="$1"
  _kc_sig="${2:-TERM}"
  if [ -n "$CMD_PKILL" ]; then
    $CMD_PKILL "-$_kc_sig" -P "$_kc_ppid" 2>/dev/null
    unset _kc_ppid _kc_sig
    return 0
  fi
  for _kc_d in /proc/[0-9]*; do
    [ -r "$_kc_d/stat" ] || continue
    # The comm field can contain spaces, so cut everything up to the closing
    # parenthesis first; ppid is then the second remaining field.
    _kc_parent=$(sed 's/.*) //' "$_kc_d/stat" 2>/dev/null | cut -d' ' -f2)
    [ "$_kc_parent" = "$_kc_ppid" ] || continue
    kill "-$_kc_sig" "${_kc_d#/proc/}" 2>/dev/null
  done
  unset _kc_ppid _kc_sig _kc_d _kc_parent
  return 0
}

# file_size <path> - stat, falling back to wc.
file_size() {
  [ -f "$1" ] || {
    printf '0'
    return 0
  }
  _fs=""
  [ -n "$CMD_STAT" ] && _fs=$($CMD_STAT -c %s "$1" 2>/dev/null)
  case "$_fs" in
    '' | *[!0-9]*) _fs=$(wc -c <"$1" 2>/dev/null | tr -d ' \t') ;;
  esac
  case "$_fs" in
    '' | *[!0-9]*) _fs=0 ;;
  esac
  printf '%s' "$_fs"
  unset _fs
}

# ── Process identity (a PID from a file is never trusted on its own) ──────────
# pid_alive <pid> - exists and is not a zombie. Builtins only (hot path).
pid_alive() {
  case "$1" in '' | 0 | *[!0-9]*) return 1 ;; esac
  [ -r "/proc/$1/stat" ] || return 1
  { read -r _pa_st <"/proc/$1/stat"; } 2>/dev/null || return 1
  _pa_st="${_pa_st##*) }"
  case "$_pa_st" in
    Z* | X* | '')
      unset _pa_st
      return 1
      ;;
  esac
  unset _pa_st
  return 0
}

# pid_is <pid> <needle> - alive AND its command line contains <needle>, so a
# PID recycled by some other process (after a reboot, say) never matches.
pid_is() {
  pid_alive "$1" || return 1
  grep -q -F -- "$2" "/proc/$1/cmdline" 2>/dev/null
}

# read_pid_file <file> - prints the number in <file>, or 0.
read_pid_file() {
  _rp=$(cat "$1" 2>/dev/null)
  case "$_rp" in
    '' | *[!0-9]*) _rp=0 ;;
  esac
  printf '%s' "$_rp"
  unset _rp
}

# uptime_s - whole seconds since boot, builtins only (no date spawn).
uptime_s() {
  { read -r _up _ </proc/uptime; } 2>/dev/null
  UPTIME_S="${_up%%.*}"
  case "$UPTIME_S" in '' | *[!0-9]*) UPTIME_S=0 ;; esac
  unset _up
}

# daemon_detach - leave the caller's cgroups and opt out of the low-memory
# killer. A watcher started from the WebUI is a child of the manager app's root
# shell, so it inherits the app's cgroup: when Android freezes or kills the
# manager, the watcher dies with it. Moving to the root cgroup and pinning
# oom_score_adj makes it behave like a boot-started service instead.
daemon_detach() {
  for _dd in /dev/cpuctl /dev/cpuset /dev/stune /dev/blkio /dev/memcg /sys/fs/cgroup; do
    [ -d "$_dd" ] || continue
    if [ -w "$_dd/cgroup.procs" ]; then
      echo "$$" >"$_dd/cgroup.procs" 2>/dev/null
    elif [ -w "$_dd/tasks" ]; then
      echo "$$" >"$_dd/tasks" 2>/dev/null
    fi
  done
  echo -1000 >"/proc/$$/oom_score_adj" 2>/dev/null
  unset _dd
  return 0
}

# spawn_detached <args...> - start a process that survives the calling shell.
# setsid, then nohup, then a plain background job with every fd redirected.
spawn_detached() {
  if [ -n "$CMD_SETSID" ]; then
    $CMD_SETSID "$@" </dev/null >/dev/null 2>&1 &
    return 0
  fi
  if [ -n "$CMD_NOHUP" ]; then
    $CMD_NOHUP "$@" </dev/null >/dev/null 2>&1 &
    return 0
  fi
  "$@" </dev/null >/dev/null 2>&1 &
  return 0
}

# ── Logging ───────────────────────────────────────────────────────────────────
LOG_LEVEL_VAL=1

_ts() { date '+%Y-%m-%d %H:%M:%S' 2>/dev/null; }

_log() {
  mkdir -p "$LOG_DIR" 2>/dev/null
  printf '[%s] %s %s\n' "$1" "$(_ts)" "$2" >>"$LOG_FILE" 2>/dev/null
}

log_error() { _log ERROR "$*"; return 0; }
log_warn() { [ "$LOG_LEVEL_VAL" -ge 1 ] && _log WARN "$*"; return 0; }
log_info() { [ "$LOG_LEVEL_VAL" -ge 1 ] && _log INFO "$*"; return 0; }
log_debug() { [ "$LOG_LEVEL_VAL" -ge 2 ] && _log DEBUG "$*"; return 0; }

log_sep() {
  [ "$LOG_LEVEL_VAL" -ge 1 ] || return 0
  mkdir -p "$LOG_DIR" 2>/dev/null
  printf '=== %s %s ===\n' "$(_ts)" "$*" >>"$LOG_FILE" 2>/dev/null
  return 0
}

log_rotate() {
  [ -f "$LOG_FILE" ] || return 0
  _lr_size=$(file_size "$LOG_FILE")
  case "$_lr_size" in
    '' | *[!0-9]*)
      unset _lr_size
      return 0
      ;;
  esac
  if [ "$_lr_size" -gt "$LOG_MAX_BYTES" ]; then
    if tail -n "$LOG_KEEP_LINES" "$LOG_FILE" >"$LOG_FILE.rot" 2>/dev/null; then
      mv -f "$LOG_FILE.rot" "$LOG_FILE" 2>/dev/null
      log_info "log rotated (was $_lr_size bytes)"
    else
      rm -f "$LOG_FILE.rot" 2>/dev/null
    fi
  fi
  unset _lr_size
  return 0
}

# ── Locking (mkdir is atomic on every filesystem Android ships) ───────────────
# lock_owner_alive <pid> - a live process of this module (its command line
# names the module dir), not just any process that got a recycled pid.
lock_owner_alive() { pid_is "$1" "$MODULE_ID"; }

# _lock_drop <lockdir> - moves a stale lock aside and removes it. mv is one
# rename: of several callers that found the same stale lock only one wins,
# so none of them can delete a lock another has just taken. The unique name
# ends in .lock, so the boot cleanup in post-fs-data.sh catches leftovers.
_lock_drop() {
  _ld_tmp="${1%.lock}.stale$$.lock"
  rm -rf "$_ld_tmp" 2>/dev/null
  if mv "$1" "$_ld_tmp" 2>/dev/null; then
    rm -rf "$_ld_tmp" 2>/dev/null
    unset _ld_tmp
    return 0
  fi
  unset _ld_tmp
  return 1
}

# lock_acquire <lockdir> [timeout_seconds]
lock_acquire() {
  _lk_path="$1"
  _lk_timeout="${2:-10}"
  _lk_i=0
  mkdir -p "$LOCK_DIR" 2>/dev/null
  while ! mkdir "$_lk_path" 2>/dev/null; do
    _lk_i=$((_lk_i + 1))
    if [ "$_lk_i" -gt "$_lk_timeout" ]; then
      # A holder killed between its mkdir and its pid write leaves a lock
      # that nothing else ever clears. Still without a pid after a whole
      # timeout, it is moved aside (only one waiter wins the mv) and removed
      # with rmdir, which fails if a pid appeared after all; then it is
      # handed back.
      if [ ! -f "$_lk_path/pid" ]; then
        _lk_tmp="${_lk_path%.lock}.stale$$.lock"
        rm -rf "$_lk_tmp" 2>/dev/null
        if mv "$_lk_path" "$_lk_tmp" 2>/dev/null; then
          if rmdir "$_lk_tmp" 2>/dev/null; then
            mkdir "$_lk_path" 2>/dev/null && break
          elif [ ! -e "$_lk_path" ]; then
            mv "$_lk_tmp" "$_lk_path" 2>/dev/null
          fi
        fi
      fi
      unset _lk_path _lk_timeout _lk_i _lk_owner _lk_tmp
      return 1
    fi
    _lk_owner=$(cat "$_lk_path/pid" 2>/dev/null)
    if [ -n "$_lk_owner" ] && ! lock_owner_alive "$_lk_owner"; then
      _lock_drop "$_lk_path"
      continue
    fi
    sleep 1
  done
  echo "$$" >"$_lk_path/pid" 2>/dev/null
  unset _lk_path _lk_timeout _lk_i _lk_owner _lk_tmp
  return 0
}

lock_release() { rm -rf "$1" 2>/dev/null; return 0; }

# True only if the lock exists AND its owner is still alive (stale locks are
# cleared here, so a crashed sync can never disable Live Sync permanently).
lock_is_held() {
  [ -d "$1" ] || return 1
  _lh_owner=$(cat "$1/pid" 2>/dev/null)
  if [ -n "$_lh_owner" ] && ! lock_owner_alive "$_lh_owner"; then
    _lock_drop "$1"
    unset _lh_owner
    return 1
  fi
  unset _lh_owner
  return 0
}

# ── Config ────────────────────────────────────────────────────────────────────
read_cfg() {
  [ -f "$CONFIG_FILE" ] || return 0
  sed -n "s/^$1=//p" "$CONFIG_FILE" 2>/dev/null | tail -n 1
}

write_cfg() {
  lock_acquire "$CONFIG_LOCK" 5 || {
    log_warn "config lock busy, $1 not written"
    return 1
  }
  _wc_tmp="$CONFIG_FILE.tmp.$$"
  # grep exits 1 for "no line left", 2 for a read error: only an error (or a
  # failed write) must stop the old file from being replaced.
  _wc_ok=1
  if [ -f "$CONFIG_FILE" ]; then
    grep -v "^$1=" "$CONFIG_FILE" 2>/dev/null >"$_wc_tmp"
    [ $? -le 1 ] || _wc_ok=0
  else
    printf '' >"$_wc_tmp" || _wc_ok=0
  fi
  [ "$_wc_ok" = 1 ] && { printf '%s=%s\n' "$1" "$2" >>"$_wc_tmp" || _wc_ok=0; }
  [ "$_wc_ok" = 1 ] && { mv -f "$_wc_tmp" "$CONFIG_FILE" 2>/dev/null || _wc_ok=0; }
  if [ "$_wc_ok" != 1 ]; then
    rm -f "$_wc_tmp" 2>/dev/null
    lock_release "$CONFIG_LOCK"
    log_warn "config file could not be rewritten, $1 not written"
    unset _wc_tmp _wc_ok
    return 1
  fi
  lock_release "$CONFIG_LOCK"
  unset _wc_tmp _wc_ok
  return 0
}

_load_log_level() {
  _llv=$(read_cfg LOG_LEVEL)
  case "$_llv" in
    0 | 1 | 2) LOG_LEVEL_VAL="$_llv" ;;
    *) LOG_LEVEL_VAL=1 ;;
  esac
  unset _llv
}

# ── Stats ─────────────────────────────────────────────────────────────────────
read_stat() {
  [ -f "$STATS_FILE" ] || return 0
  sed -n "s/^$1=//p" "$STATS_FILE" 2>/dev/null | tail -n 1
}

# write_stats KEY=VALUE [KEY=VALUE ...] - one locked read-modify-write for all
# keys, so the watcher and a UI-triggered sync can never clobber each other.
write_stats() {
  lock_acquire "$STATS_LOCK" 5 || {
    log_debug "stats lock busy, dropping: $*"
    return 1
  }
  _ws_tmp="$STATS_FILE.tmp.$$"
  # Any failed step (a full /data, a read error) leaves the old file as it
  # is: it must never be replaced by just the new keys - the bootloop
  # guard's BLOCKED lives here. grep exits 1 for "no line left", 2 for errors.
  _ws_ok=1
  if [ -f "$STATS_FILE" ]; then
    cp -f "$STATS_FILE" "$_ws_tmp" 2>/dev/null || _ws_ok=0
  else
    printf '' >"$_ws_tmp" || _ws_ok=0
  fi
  for _ws_pair in "$@"; do
    [ "$_ws_ok" = 1 ] || break
    _ws_key="${_ws_pair%%=*}"
    grep -v "^$_ws_key=" "$_ws_tmp" >"$_ws_tmp.n" 2>/dev/null
    [ $? -le 1 ] || { _ws_ok=0; break; }
    mv -f "$_ws_tmp.n" "$_ws_tmp" 2>/dev/null || { _ws_ok=0; break; }
    printf '%s\n' "$_ws_pair" >>"$_ws_tmp" || _ws_ok=0
  done
  [ "$_ws_ok" = 1 ] && { mv -f "$_ws_tmp" "$STATS_FILE" 2>/dev/null || _ws_ok=0; }
  if [ "$_ws_ok" != 1 ]; then
    rm -f "$_ws_tmp" "$_ws_tmp.n" 2>/dev/null
    lock_release "$STATS_LOCK"
    log_warn "stats file could not be rewritten, dropping: $*"
    unset _ws_tmp _ws_pair _ws_key _ws_ok
    return 1
  fi
  lock_release "$STATS_LOCK"
  unset _ws_tmp _ws_pair _ws_key _ws_ok
  return 0
}

del_stat() {
  lock_acquire "$STATS_LOCK" 5 || return 1
  _ds_tmp="$STATS_FILE.tmp.$$"
  [ -f "$STATS_FILE" ] || {
    lock_release "$STATS_LOCK"
    unset _ds_tmp
    return 0
  }
  grep -v "^$1=" "$STATS_FILE" 2>/dev/null >"$_ds_tmp"
  if [ $? -gt 1 ] || ! mv -f "$_ds_tmp" "$STATS_FILE" 2>/dev/null; then
    rm -f "$_ds_tmp" 2>/dev/null
    lock_release "$STATS_LOCK"
    log_warn "stats file could not be rewritten, $1 not deleted"
    unset _ds_tmp
    return 1
  fi
  lock_release "$STATS_LOCK"
  unset _ds_tmp
  return 0
}

# ── Boot fail counter ─────────────────────────────────────────────────────────
read_fail_count() {
  _fc=$(cat "$FAIL_FILE" 2>/dev/null)
  case "$_fc" in
    '' | *[!0-9]*) _fc=0 ;;
  esac
  printf '%s' "$_fc"
  unset _fc
}

write_fail_count() {
  mkdir -p "$DATA_DIR" 2>/dev/null
  # Written aside and moved into place: a write cut short in place leaves an
  # empty or partial file, which read_fail_count takes as 0 (guard cleared).
  _wf_tmp="$FAIL_FILE.tmp.$$"
  if printf '%s\n' "$1" >"$_wf_tmp" 2>/dev/null && mv -f "$_wf_tmp" "$FAIL_FILE" 2>/dev/null; then
    unset _wf_tmp
    return 0
  fi
  rm -f "$_wf_tmp" 2>/dev/null
  log_warn "boot fail counter could not be written, kept at $(read_fail_count)"
  unset _wf_tmp
  return 1
}

# guard_blocked - true while the bootloop guard holds injection back: the
# marker file or the BLOCKED stat. Either is enough, so one dropped write
# (stats lock busy, full /data) cannot clear the guard.
guard_blocked() {
  [ -f "$BLOCK_MARKER" ] || [ "$(read_stat BLOCKED)" = "1" ]
}

# ── Small utilities ───────────────────────────────────────────────────────────
is_mounted() { grep -q " $1 " /proc/mounts 2>/dev/null; }

# count_files <dir> - regular files that are not empty (an empty one in the
# stage or the store is Android's mark for a removed certificate).
count_files() {
  [ -d "$1" ] || {
    printf '0'
    return 0
  }
  _cf=0
  for _cf_f in "$1"/*; do
    [ -f "$_cf_f" ] && [ -s "$_cf_f" ] || continue
    _cf=$((_cf + 1))
  done
  printf '%s' "$_cf"
  unset _cf _cf_f
}

dir_has_files() { [ -n "$(ls -A "$1" 2>/dev/null)" ]; }

# The directory the platform actually reads CA certificates from.
trust_store_dir() {
  if [ "$SDK" -ge 34 ]; then
    printf '%s' "$APEX_CONSCRYPT_DIR"
  else
    printf '%s' "$SYSTEM_CERT_DIR"
  fi
}

wait_for_prop() { # wait_for_prop <prop> <value> <timeout>
  _wp_i=0
  while [ "$_wp_i" -lt "$3" ]; do
    [ "$(getprop "$1" 2>/dev/null)" = "$2" ] && {
      unset _wp_i
      return 0
    }
    sleep 1
    _wp_i=$((_wp_i + 1))
  done
  unset _wp_i
  return 1
}

# Found by argv0 like the namespace work: a pgrep by name misses zygote64
# where its process name is "main".
wait_for_zygote() { # wait_for_zygote <timeout>
  _wz_i=0
  while [ "$_wz_i" -lt "$1" ]; do
    if [ -n "$(zygote_pids)" ]; then
      printf '%s' "$_wz_i"
      unset _wz_i
      return 0
    fi
    sleep 1
    _wz_i=$((_wz_i + 1))
  done
  printf '%s' "$_wz_i"
  unset _wz_i
  return 1
}

# ── Permissions ───────────────────────────────────────────────────────────────
# One entry point, branching internally - calling the wrong variant for the
# running Android version is no longer possible. Only the files get 0644: a
# recursive chmod would leave the live store dir without search permission
# for every app until the chmod 755 that follows.
fix_permissions() {
  _fp_dir="$1"
  [ -d "$_fp_dir" ] || return 1
  if [ "$SDK" -ge 34 ]; then
    chown -R system:system "$_fp_dir" 2>/dev/null
    chown root:shell "$_fp_dir" 2>/dev/null
    chmod 644 "$_fp_dir"/* 2>/dev/null
    chmod 755 "$_fp_dir" 2>/dev/null
    touch -c -t 197001010800 "$_fp_dir"/* 2>/dev/null
    touch -t 197001010800 "$_fp_dir" 2>/dev/null
  else
    chown -R root:root "$_fp_dir" 2>/dev/null
    chmod 644 "$_fp_dir"/* 2>/dev/null
    chmod 755 "$_fp_dir" 2>/dev/null
    touch -c -t 200901010800 "$_fp_dir"/* 2>/dev/null
    touch -t 200901010800 "$_fp_dir" 2>/dev/null
  fi
  unset _fp_dir
  return 0
}

# Read the SELinux label of a directory (empty string if unavailable).
read_selinux_context() {
  _rsc=$(ls -Zd "$1" 2>/dev/null | awk '{print $1}')
  case "$_rsc" in
    '' | '?') _rsc="" ;;
  esac
  printf '%s' "$_rsc"
  unset _rsc
}

# apply_selinux_context <context-or-empty> <target>
apply_selinux_context() {
  [ "$(getenforce 2>/dev/null)" = "Enforcing" ] || return 0
  if [ -n "$1" ]; then
    chcon -R "$1" "$2" 2>/dev/null
  else
    chcon -R "u:object_r:system_security_cacerts_file:s0" "$2" 2>/dev/null ||
      chcon -R "u:object_r:system_file:s0" "$2" 2>/dev/null
  fi
  return 0
}

# ── cacerts-added ownership ───────────────────────────────────────────────────
# v3.1 and older created $USER_CERT_DIR as root:root 0755 at every boot. Android
# creates it itself (system:system 0755) when the first user certificate is
# installed, and KeyChain - running as uid system - cannot write into a
# root-owned one, so on a device without user certificates that mkdir made
# installing the first one impossible. Undo it:
#   root-owned and empty     -> rmdir; Android recreates it correctly
#   root-owned with files    -> chown system:system, chmod 0755
#   owned by anyone else     -> left alone
repair_user_cert_dir() {
  [ -d "$USER_CERT_DIR" ] || return 0
  _ru_uid=""
  [ -n "$CMD_STAT" ] && _ru_uid=$($CMD_STAT -c %u "$USER_CERT_DIR" 2>/dev/null)
  case "$_ru_uid" in
    '' | *[!0-9]*) _ru_uid=$(ls -ldn "$USER_CERT_DIR" 2>/dev/null | awk '{print $3}') ;;
  esac
  if [ "$_ru_uid" != "0" ]; then
    unset _ru_uid
    return 0
  fi
  unset _ru_uid
  if rmdir "$USER_CERT_DIR" 2>/dev/null; then
    log_info "Removed an empty root-owned $USER_CERT_DIR (left by an older version) - Android recreates it with the right owner"
    return 0
  fi
  chown 1000:1000 "$USER_CERT_DIR" 2>/dev/null
  chmod 0755 "$USER_CERT_DIR" 2>/dev/null
  restorecon "$USER_CERT_DIR" 2>/dev/null
  log_warn "$USER_CERT_DIR was owned by root - changed to system:system so Android can add certificates"
  return 0
}

# ── Pre-v3 drop-in dir ────────────────────────────────────────────────────────
# Any adb shell can write to $LEGACY_CUSTOM_CERT_DIR, so it is never imported,
# neither here at boot nor by customize.sh at install - that would let anyone
# with adb add a system-trusted CA. It is only reported, and left alone.
migrate_legacy() {
  [ -d "$LEGACY_CUSTOM_CERT_DIR" ] || return 0
  log_warn "$LEGACY_CUSTOM_CERT_DIR exists - not imported (any adb shell can write there); put custom certificates in $CUSTOM_CERT_DIR as root"
  return 0
}
