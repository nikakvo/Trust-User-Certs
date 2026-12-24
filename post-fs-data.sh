#!/system/bin/sh
# shellcheck shell=ash disable=SC1091
#
# post-fs-data.sh - early boot stage.
#   Android <= 13 : inject now (tmpfs over /system/etc/security/cacerts works here)
#   Android >= 14 : only mark the work as deferred; the conscrypt APEX is mounted
#                   but not finalised yet, so a bind mount here fails.

MODDIR="${0%/*}"
case "$MODDIR" in
  '' | "$0") MODDIR="/data/adb/modules/trust-user-certs" ;;
esac

. "$MODDIR/sh/common.sh"
. "$MODDIR/sh/inject.sh"

# $USER_CERT_DIR is NOT created here: a root-owned cacerts-added stops Android
# (KeyChain runs as uid system) from adding the first user certificate.
mkdir -p "$DATA_DIR" "$LOG_DIR" "$LOCK_DIR" "$CUSTOM_CERT_DIR" 2>/dev/null
# Temp files of a run killed between its write and its mv. Nothing else runs
# this early, so none of them belongs to a live writer.
rm -f "$FAIL_FILE".tmp.* "$STATS_FILE".tmp.* "$CONFIG_FILE".tmp.* "$SYNC_STATE_FILE".tmp.* 2>/dev/null

_load_log_level
log_rotate
log_sep "post-fs-data (SDK $SDK)"
log_tools

migrate_legacy

# Locks never survive a reboot, nor do the namespace result files of an
# inject the reboot cut short.
rm -rf "$LOCK_DIR"/*.lock 2>/dev/null
rm -f "$LOCK_DIR"/ns_bind.* "$LOCK_DIR"/ns_unmount.* 2>/dev/null

write_stats "BOOT_STAGE=post-fs-data" "LIVESYNC_STATUS=stopped" "LIVESYNC_PID=0"

FAIL_COUNT=$(read_fail_count)
if [ "$FAIL_COUNT" -ge "$FAIL_LIMIT" ]; then
  log_error "Boot fail counter is $FAIL_COUNT (limit $FAIL_LIMIT) - injection disabled to prevent a bootloop."
  log_error "Reset it from the WebUI or with: sh $MODDIR/service.sh --reset-fail"
  printf '%s\n' "$FAIL_COUNT" >"$BLOCK_MARKER" 2>/dev/null ||
    log_error "Could not write $BLOCK_MARKER"
  write_stats "INJECT_OK=0" "BLOCKED=1"
  exit 0
fi

# Counted up here, cleared in service.sh once the device has actually finished
# booting. Clearing it right after a successful mount (as v2 did) made the
# bootloop guard useless.
write_fail_count $((FAIL_COUNT + 1)) ||
  log_error "Boot attempt could not be counted (fail counter stays at $FAIL_COUNT)"
# Not blocked (also after a counter reset by hand): no marker may survive.
rm -f "$BLOCK_MARKER" 2>/dev/null
write_stats "BLOCKED=0"

if [ "$SDK" -le 33 ]; then
  if inject_low; then
    log_info "Injection complete (Android <= 13)"
  else
    log_error "Injection failed (Android <= 13)"
  fi
else
  log_info "Android >= 14 - deferring injection to service.sh"
  mkdir -p "$CERT_STAGE" 2>/dev/null
  write_stats "DEFERRED=1"
fi
