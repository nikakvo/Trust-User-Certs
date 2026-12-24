#!/system/bin/sh
# shellcheck shell=ash
#
# action.sh - the root manager's Action button (Magisk v28+, KernelSU,
# APatch): prints the module status (naming every certificate with a wrong
# file name and the name it needs), then runs one Live Sync pass. It never
# runs Force Inject, so it cannot lift the bootloop guard. Exit code: the
# sync's.

MODDIR="${0%/*}"
case "$MODDIR" in
  '' | "$0") MODDIR="/data/adb/modules/trust-user-certs" ;;
esac
# Absolute: a manager may run `cd <module dir> && sh ./action.sh`, and the
# service.sh started below is told apart from other processes (locks, the
# watcher) by the module path in its command line.
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd) || MODDIR="/data/adb/modules/trust-user-certs"
SVC="$MODDIR/service.sh"

num() {
  case "$1" in
    '' | *[!0-9]*) echo 0 ;;
    *) echo "$1" ;;
  esac
}

st_ver="" st_sdk=0 st_mounted=0 st_store=0 st_users=0 st_trusted=0 st_excl=0
st_bad=0 st_cust=0 st_ctrusted=0 st_cexcl=0 st_cbad=0 st_blocked=0 st_fail=0
st_limit=3 st_watcher="" st_mode="" st_ok=0
NL='
'
# Lines of key=value; no here-document (its temp file needs a writable TMPDIR).
set -f
IFS=$NL
for l in $(sh "$SVC" --status 2>/dev/null); do
  k=${l%%=*} v=${l#*=}
  case "$k" in
    VERSION) st_ver=$v ;;
    SDK) st_sdk=$(num "$v") ;;
    MOUNTED) st_mounted=$v ;;
    STORE_CERTS) st_store=$(num "$v") ;;
    USER_CERTS) st_users=$(num "$v") ;;
    USER_TRUSTED) st_trusted=$(num "$v") ;;
    USER_EXCLUDED) st_excl=$(num "$v") ;;
    USER_BADNAME) st_bad=$(num "$v") ;;
    CUSTOM_CERTS) st_cust=$(num "$v") ;;
    CUSTOM_TRUSTED) st_ctrusted=$(num "$v") ;;
    CUSTOM_EXCLUDED) st_cexcl=$(num "$v") ;;
    CUSTOM_BADNAME) st_cbad=$(num "$v") ;;
    BLOCKED) st_blocked=$v ;;
    FAIL) st_fail=$(num "$v") ;;
    FAIL_LIMIT) st_limit=$(num "$v") ;;
    WATCHER) st_watcher=$v ;;
    WATCH_MODE) st_mode=$v ;;
    rc) [ "$v" = 0 ] && st_ok=1 ;;
  esac
done

echo "TrustUserCerts ${st_ver:-?}"
if [ "$st_ok" != 1 ]; then
  echo "Status: unknown (service.sh --status did not answer)"
else
  want=$((st_users - st_excl))
  cwant=$((st_cust - st_cexcl))
  bad=$((st_bad + st_cbad))
  if [ "$st_blocked" = 1 ]; then
    state="BLOCKED - the bootloop guard is active"
  elif [ "$st_mounted" = 1 ] && [ "$st_store" -gt 0 ] &&
    [ "$st_trusted" -eq "$want" ] && [ "$st_ctrusted" -eq "$cwant" ]; then
    if [ $((want + cwant)) -gt 0 ]; then state="WORKING"; else state="READY - no certificates installed"; fi
  elif [ "$st_mounted" = 1 ] && [ "$st_store" -gt 0 ]; then
    if [ "$bad" -gt 0 ]; then
      state="PARTIAL - $bad certificate(s) with a wrong file name"
    else
      state="PARTIAL - not every certificate is in the store"
    fi
  else
    state="NOT WORKING - the trust store is not overlaid"
  fi
  if [ "$st_sdk" -ge 34 ]; then store="apex"; else store="system"; fi
  echo "Status: $state"
  echo "Store: $st_store certificates ($store)"
  line="User certificates: $st_trusted/$want trusted"
  [ "$st_excl" -gt 0 ] && line="$line, $st_excl excluded by rule"
  echo "$line"
  if [ "$st_cust" -gt 0 ]; then
    line="Custom certificates: $st_ctrusted/$cwant trusted"
    [ "$st_cexcl" -gt 0 ] && line="$line, $st_cexcl excluded by rule"
    echo "$line"
  fi
  if [ "$bad" -gt 0 ]; then
    # Counted as in --status: in the store, not excluded by a rule, and a
    # name Android never looks up. A subshell with default word splitting
    # and globbing: the tool prefixes common.sh resolves can be two words
    # ("busybox od"), and the certificate dirs are globbed.
    (
      set +f
      unset IFS
      . "$MODDIR/sh/common.sh"
      . "$MODDIR/sh/inject.sh"
      store=$(trust_store_dir)
      echo "Wrong file name (Android ignores these files):"
      for f in "$CUSTOM_CERT_DIR"/* "$USER_CERT_DIR"/*; do
        [ -f "$f" ] && ! user_mark "$f" && [ -f "$store/${f##*/}" ] || continue
        cmp -s "$f" "$store/${f##*/}" 2>/dev/null || ! cert_excluded "$f" || continue
        gap=""
        if cert_name_ok "$f"; then gap=$(cert_gap "$f" "$store") || continue; fi
        if [ "${f%/*}" = "$CUSTOM_CERT_DIR" ]; then src=custom; else src=user; fi
        h=$(cert_name_hash "$f")
        if [ -z "$h" ]; then
          echo "  $src ${f##*/}: is not named <subject_hash_old>.0"
        elif [ "$src" = custom ]; then
          echo "  $src ${f##*/}: rename it to $h.${gap:-0}"
        else
          echo "  $src ${f##*/}: Android looks it up as $h.${gap:-0}"
        fi
      done
    )
  fi
  case "$st_watcher" in
    running) echo "Live Sync: running (${st_mode:-?})" ;;
    dead) echo "Live Sync: on, but the watcher is not running" ;;
    *) echo "Live Sync: off" ;;
  esac
  echo "Fail counter: $st_fail/$st_limit"
fi

echo ""
echo "Syncing..."
sy_rc="" sy_blocked=0 sy_watcher=""
for l in $(sh "$SVC" --sync 2>/dev/null); do
  k=${l%%=*} v=${l#*=}
  case "$k" in
    rc) sy_rc=$v ;;
    blocked) sy_blocked=$v ;;
    watcher) sy_watcher=$v ;;
  esac
done
if [ "$sy_blocked" = 1 ]; then
  echo "Sync skipped - the bootloop guard is active. Reset Fail Counter or Force Inject (WebUI or service.sh) lifts it."
elif [ "$sy_rc" = 0 ]; then
  echo "Sync complete"
else
  echo "Sync failed - see /data/adb/trust-user-certs/logs/service.log"
fi
case "$sy_watcher" in
  restarted) echo "Live Sync watcher restarted" ;;
  failed) echo "Live Sync watcher could not be started" ;;
esac
case "$sy_rc" in
  '' | *[!0-9]*) exit 1 ;;
esac
exit "$sy_rc"
