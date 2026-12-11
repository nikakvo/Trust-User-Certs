#!/system/bin/sh
# uninstall.sh - runs when the module is removed via Magisk/KSU/APatch. The
# root manager runs it at the next boot, in its post-fs-data stage, before the
# module boot scripts of that boot - so the module's own scripts no longer run
# then. In a late-load root mode that stage comes with the system already up;
# a manager removing all modules at once may also run it right away.

DATA_DIR="/data/adb/trust-user-certs"

# Stop the Live Sync watcher and its inotifyd - but only processes that really
# are ours: a PID file can point at a recycled PID. Self-contained on purpose
# (the module files may already be gone when this runs).
tuc_pid() {
  _p=$(cat "$1" 2>/dev/null)
  case "$_p" in '' | *[!0-9]*) _p=0 ;; esac
  printf '%s' "$_p"
}
tuc_is() { [ "$1" -gt 0 ] && [ -r "/proc/$1/cmdline" ] && grep -q -F -- "$2" "/proc/$1/cmdline" 2>/dev/null; }

PID=$(tuc_pid "$DATA_DIR/watcher.pid")
if tuc_is "$PID" "trust-user-certs/service.sh"; then
  kill "$PID" 2>/dev/null
  sleep 1
  tuc_is "$PID" "trust-user-certs/service.sh" && kill -9 "$PID" 2>/dev/null
fi
PID=$(tuc_pid "$DATA_DIR/inotifyd.pid")
if tuc_is "$PID" "inotifyd" && tuc_is "$PID" "/data/misc/user/0"; then
  kill "$PID" 2>/dev/null
fi

# Unmount any overlay still there. At a normal boot that removes the module
# nothing has mounted it yet, but a late load repeated in the same session or
# a manager that runs this script at once can find it mounted.
umount /apex/com.android.conscrypt/cacerts 2>/dev/null
umount /system/etc/security/cacerts 2>/dev/null

rm -rf "$DATA_DIR"
# /data/local/tmp/cert (the pre-v3 drop-in dir) is left alone: the module never
# imported from it, and the files in it are the user's.
# A staging dir still mounted (an inject that could not release it) can be the
# very tmpfs bound over the trust store: deleting inside it would empty the
# store for every app. Unmounted first; never deleted while mounted.
for d in /mnt/tuc_instaler /mnt/tuc_stage; do
  umount -l "$d" 2>/dev/null
  grep -q " $d " /proc/mounts 2>/dev/null || rm -rf "$d"
done
