#!/system/bin/sh
# shellcheck shell=ash disable=SC3043
#
# inject.sh - certificate staging and trust-store injection.
# Requires sh/common.sh to be sourced first.

# sizes_match <dst> <src>... - true if every regular file of the sources is in
# <dst> with the size it has in the last source holding that name (a later
# source overrides an earlier one, as the copies do). Prints every name that
# is missing or has another size. A full /data or tmpfs can leave a file out,
# empty or cut part way. A link in the user dir is no file of that source (the
# stage skips it); a link anywhere else counts by its target, as cp copies it.
# Android's empty mark in the user dir (user_mark) is not expected either: a
# stock certificate of that name stays.
# One wc per directory and one awk in all; without any awk, a slower loop with
# one wc per file.
_sm_src() { [ -f "$1" ] && { [ "${1%/*}" != "$USER_CERT_DIR" ] || { [ ! -L "$1" ] && [ -s "$1" ]; }; }; }
sizes_match() {
  _sm_dst="$1"
  shift
  if [ -z "$CMD_AWK" ]; then
    _sm_rc=0
    while [ $# -gt 0 ]; do
      _sm_s="$1"
      shift
      for _sm_f in "$_sm_s"/*; do
        _sm_src "$_sm_f" || continue
        _sm_n="${_sm_f##*/}"
        _sm_later=0
        for _sm_l in "$@"; do
          _sm_src "$_sm_l/$_sm_n" && { _sm_later=1; break; }
        done
        [ "$_sm_later" = 1 ] && continue
        if [ ! -f "$_sm_dst/$_sm_n" ] ||
          [ "$(wc -c <"$_sm_f")" != "$(wc -c <"$_sm_dst/$_sm_n")" ]; then
          printf '%s\n' "$_sm_n"
          _sm_rc=1
        fi
      done
    done
    unset _sm_dst _sm_s _sm_f _sm_n _sm_later _sm_l
    return "$_sm_rc"
  fi
  _sm_out=$({
    for _sm_d in "$@"; do
      (
        set --
        for _sm_f in "$_sm_d"/*; do
          _sm_src "$_sm_f" && set -- "$@" "$_sm_f"
        done
        [ $# -eq 0 ] || wc -c "$@" 2>/dev/null
      )
    done
    echo '--'
    wc -c "$_sm_dst"/* 2>/dev/null
  } | $CMD_AWK '
    $0 == "--" { dst = 1; next }
    {
      s = $1; p = $0
      sub(/^[ \t]*[0-9]+[ \t]+/, "", p)
      if (index(p, "/") == 0) next
      n = p; sub(/.*\//, "", n)
      if (dst) D[n] = s; else W[n] = s
    }
    END {
      bad = 0
      for (n in W) if (!(n in D) || D[n] != W[n]) { print n; bad = 1 }
      exit bad
    }')
  _sm_rc=$?
  # wc also lists directories; the copies skip them, so only names that are
  # a regular file in some source are a shortfall (checked on this path only).
  if [ "$_sm_rc" -ne 0 ]; then
    _sm_out=$(printf '%s\n' "$_sm_out" | while IFS= read -r _sm_n; do
      for _sm_d in "$@"; do
        _sm_src "$_sm_d/$_sm_n" && { printf '%s\n' "$_sm_n"; break; }
      done
    done)
    _sm_rc=0
    [ -z "$_sm_out" ] || { printf '%s\n' "$_sm_out"; _sm_rc=1; }
  fi
  unset _sm_dst _sm_d _sm_out _sm_n
  return "$_sm_rc"
}

# ── What the trust store was built from ───────────────────────────────────────
# Directory mtimes change on create/delete/rename; file mtimes and sizes catch
# an in-place overwrite (cp -f into the custom dir).
poll_fingerprint() {
  if [ -n "$CMD_STAT" ]; then
    $CMD_STAT -c '%n %Y %s' "$USER_CERT_DIR" "$USER_CERT_DIR"/* \
      "$CUSTOM_CERT_DIR" "$CUSTOM_CERT_DIR"/* 2>/dev/null
  else
    ls -la "$USER_CERT_DIR" "$CUSTOM_CERT_DIR" 2>/dev/null
  fi
}

# change_missed - true if the certificates changed after the trust store was
# last built (Live Sync was off, or the watcher had not started yet), or that
# build failed. Only for an overlay that is mounted: a starting watcher
# refreshes one, it never mounts one on its own.
change_missed() {
  guard_blocked && return 1
  is_mounted "$(trust_store_dir)" || return 1
  [ "$(cat "$SYNC_STATE_FILE" 2>/dev/null)" != "$(poll_fingerprint)" ]
}

# ── Pristine snapshot of the OS trust store ───────────────────────────────────
# Taken only while our own overlay is NOT active, so re-staging never feeds our
# merged set back into itself. This is what makes cert *removal* propagate:
# the stage is rebuilt from the pristine base every time.
refresh_base_certs() {
  _rb_live=$(trust_store_dir)

  if is_mounted "$_rb_live"; then
    log_debug "Trust store already overlaid - keeping cached base snapshot"
    unset _rb_live
    return 0
  fi

  mkdir -p "$BASE_CERT_DIR" 2>/dev/null
  if dir_has_files "$_rb_live"; then
    rm -f "$BASE_CERT_DIR"/* 2>/dev/null
    cp -f "$_rb_live"/* "$BASE_CERT_DIR"/ 2>/dev/null
    # Every file must have arrived whole.
    if ! _rb_bad=$(sizes_match "$BASE_CERT_DIR" "$_rb_live"); then
      log_error "Base snapshot incomplete: $(printf '%s\n' "$_rb_bad" | head -n 1) not copied whole from $_rb_live (is /data full?)"
      unset _rb_live _rb_bad
      return 1
    fi
    log_debug "Base snapshot refreshed: $(count_files "$BASE_CERT_DIR") certs from $_rb_live"
    unset _rb_bad
  else
    log_warn "Live trust store $_rb_live is empty - snapshot not refreshed"
  fi
  unset _rb_live
  return 0
}

# cert_has <pattern> <file> - the pattern (grep basic regex) is searched in
# the certificate itself. A PEM file is base64 text, so a subject name never
# appears in it literally: its body is decoded and searched as DER too.
cert_has() {
  grep -q -- "$1" "$2" 2>/dev/null && return 0
  [ -n "$CMD_BASE64" ] || return 1
  grep -q -- '-----BEGIN' "$2" 2>/dev/null || return 1
  sed -n '/-----BEGIN/,/-----END/p' "$2" 2>/dev/null | grep -v -- '-----' | tr -d '\r' |
    $CMD_BASE64 -d 2>/dev/null | grep -q -- "$1"
}

# ── Exclusion rules (AdGuard & friends) ───────────────────────────────────────
# Hash rules match <hash>.* in the stage. Subject rules are matched only against
# certificates that came from the user/custom stores - scanning all ~150 system
# certs on every sync was pure overhead.
# remove_conflicting_certs <stage> [<stock source>] - the stock source is the
# dir the stage took its stock certificates from (default: the snapshot).
remove_conflicting_certs() {
  _rc_dir="$1"
  _rc_stock="${2:-$BASE_CERT_DIR}"

  if [ -f "$EXCLUDE_HASH_FILE" ]; then
    while IFS= read -r _rc_hash || [ -n "$_rc_hash" ]; do
      _rc_hash="${_rc_hash%"$CR"}" # a rules file saved on Windows
      case "$_rc_hash" in
        '' | '#'*) continue ;;
      esac
      # A rule is a subject hash, never a path: anything else is skipped.
      case "$_rc_hash" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
        *)
          log_warn "exclude_hashes: '$_rc_hash' is not an 8-digit lowercase hex hash - ignored"
          continue
          ;;
      esac
      if [ -f "$_rc_dir/$_rc_hash.0" ] || [ -n "$(ls "$_rc_dir/$_rc_hash".* 2>/dev/null)" ]; then
        rm -f "$_rc_dir/$_rc_hash".* 2>/dev/null
        log_debug "Excluded by hash: $_rc_hash"
      fi
    done <"$EXCLUDE_HASH_FILE"
  fi

  [ -f "$EXCLUDE_SUBJ_FILE" ] || {
    unset _rc_dir _rc_stock _rc_hash
    return 0
  }
  [ -s "$EXCLUDE_SUBJ_FILE" ] || {
    unset _rc_dir _rc_stock _rc_hash
    return 0
  }

  for _rc_src in "$USER_CERT_DIR" "$CUSTOM_CERT_DIR"; do
    [ -d "$_rc_src" ] || continue
    for _rc_f in "$_rc_src"/*; do
      [ -f "$_rc_f" ] || continue
      _rc_base="${_rc_f##*/}"
      [ -f "$_rc_dir/$_rc_base" ] || continue
      # A custom certificate of the same name is the staged one: it is
      # judged in its own pass.
      [ "$_rc_src" = "$USER_CERT_DIR" ] && [ -f "$CUSTOM_CERT_DIR/$_rc_base" ] && continue
      if _rc_pat=$(rule_subject_match "$_rc_f"); then
        rm -f "$_rc_dir/$_rc_base" 2>/dev/null
        log_debug "Excluded by subject '$_rc_pat': $_rc_base"
        # The certificate it shadowed under that name (a stock one, or the
        # user one a custom one replaced) is staged again.
        for _rc_low in "$USER_CERT_DIR" "$_rc_stock"; do
          [ "$_rc_low" != "$_rc_src" ] && [ -f "$_rc_low/$_rc_base" ] && [ ! -L "$_rc_low/$_rc_base" ] || continue
          user_mark "$_rc_low/$_rc_base" && [ -f "$_rc_stock/$_rc_base" ] && continue
          [ "$_rc_low" = "$USER_CERT_DIR" ] && rule_subject_match "$_rc_low/$_rc_base" >/dev/null && continue
          # The live store (no snapshot) can hold the excluded cert itself.
          [ "$_rc_low" != "$BASE_CERT_DIR" ] && cmp -s "$_rc_low/$_rc_base" "$_rc_f" 2>/dev/null && continue
          cp -f "$_rc_low/$_rc_base" "$_rc_dir/" 2>/dev/null
          if [ "$(wc -c <"$_rc_low/$_rc_base")" != "$(wc -c 2>/dev/null <"$_rc_dir/$_rc_base")" ]; then
            log_error "Staging failed: $_rc_base was not copied whole from $_rc_low (is /data full?)"
            unset _rc_dir _rc_stock _rc_hash _rc_src _rc_f _rc_base _rc_pat _rc_low
            return 1
          fi
          break
        done
      fi
    done
  done

  unset _rc_dir _rc_stock _rc_hash _rc_src _rc_f _rc_base _rc_pat _rc_low
  return 0
}

# rule_subject_match <file> - prints the first exclude_subjects pattern found
# in the certificate (rc 0), or nothing (rc 1).
rule_subject_match() {
  [ -s "$EXCLUDE_SUBJ_FILE" ] || return 1
  while IFS= read -r _rs_pat || [ -n "$_rs_pat" ]; do
    _rs_pat="${_rs_pat%"$CR"}"
    case "$_rs_pat" in
      '' | '#'*) continue ;;
    esac
    # Only spaces and tabs: a blank line. As a pattern it matched every
    # certificate.
    case "$_rs_pat" in
      *[!" 	"]*) ;;
      *) continue ;;
    esac
    if cert_has "$_rs_pat" "$1"; then
      printf '%s\n' "$_rs_pat"
      unset _rs_pat
      return 0
    fi
  done <"$EXCLUDE_SUBJ_FILE"
  unset _rs_pat
  return 1
}

# cert_excluded <file> - true if a rule drops this user/custom certificate:
# an exclude_hashes line names the part of its file name before the dot, or
# an exclude_subjects pattern is in it. The same rules the staging applies;
# --status and --certs use this, not the stage.
cert_excluded() {
  _ce_h="${1##*/}"
  _ce_h="${_ce_h%%.*}"
  if [ -f "$EXCLUDE_HASH_FILE" ]; then
    while IFS= read -r _ce_l || [ -n "$_ce_l" ]; do
      [ "${_ce_l%"$CR"}" = "$_ce_h" ] || continue
      case "$_ce_h" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
          unset _ce_h _ce_l
          return 0
          ;;
      esac
    done <"$EXCLUDE_HASH_FILE"
  fi
  unset _ce_h _ce_l
  rule_subject_match "$1" >/dev/null
}

# ── Custom certs ──────────────────────────────────────────────────────────────
# Copied into the stage ONLY. The pre-v3 code also wrote them into
# $USER_CERT_DIR, which re-triggered the inotify watcher on every inject.
copy_custom_certs() {
  _cc_dst="$1"
  [ -d "$CUSTOM_CERT_DIR" ] || return 0
  dir_has_files "$CUSTOM_CERT_DIR" || return 0

  for _cc_f in "$CUSTOM_CERT_DIR"/*; do
    [ -f "$_cc_f" ] || continue
    _cc_base="${_cc_f##*/}"
    if ! cert_name_ok "$_cc_f"; then
      _cc_hash=$(cert_name_hash "$_cc_f")
      if [ -n "$_cc_hash" ]; then
        log_warn "Custom cert '$_cc_base' has the wrong file name - Android ignores it, rename it to $_cc_hash.0"
      else
        log_warn "Custom cert '$_cc_base' is not named <subject_hash_old>.0 - Android ignores it"
      fi
    fi
    cp -f "$_cc_f" "$_cc_dst"/ 2>/dev/null
  done
  # After the copies: <hash>.0 can come later in the list than <hash>.10.
  # cert_gap first: it starts no program and is false for every normal name,
  # cert_name_ok computes the subject hash again (this runs at every sync).
  for _cc_f in "$CUSTOM_CERT_DIR"/*; do
    [ -f "$_cc_f" ] && _cc_hash=$(cert_gap "$_cc_f" "$_cc_dst") && cert_name_ok "$_cc_f" || continue
    _cc_base="${_cc_f##*/}"
    log_warn "Custom cert '$_cc_base' has a number Android never reaches - rename it to ${_cc_base%.*}.$_cc_hash"
  done

  log_debug "Custom certs staged from $CUSTOM_CERT_DIR"
  unset _cc_dst _cc_f _cc_base _cc_hash
  return 0
}

# ── Build the full certificate set ────────────────────────────────────────────
# Returns 1 if any copy came up short (a full /data, say). The callers then
# leave the trust store alone: sync_store deletes whatever is not staged, and
# a mount of a short stage would hide the stock certificates from every app.
stage_certs() {
  # Taken before anything is read, so a change made meanwhile differs from
  # it. Kept only once verify_inject finds the store right.
  rm -f "$SYNC_STATE_FILE" 2>/dev/null
  SYNC_STATE=$(poll_fingerprint)

  refresh_base_certs || return 1

  mkdir -p "$CERT_STAGE" 2>/dev/null
  rm -f "$CERT_STAGE"/* 2>/dev/null

  cp -f "$BASE_CERT_DIR"/* "$CERT_STAGE"/ 2>/dev/null
  _sc_src="$BASE_CERT_DIR"

  if ! dir_has_files "$CERT_STAGE"; then
    log_warn "Base snapshot empty - falling back to the live store"
    _sc_src=$(trust_store_dir)
    cp -f "$_sc_src"/* "$CERT_STAGE"/ 2>/dev/null
  fi

  if dir_has_files "$USER_CERT_DIR"; then
    # Regular files only: Android (uid system) owns this dir, and cp follows a
    # link - root would copy its target, any root-only file, into the store
    # every app reads (a FIFO would block the copy).
    for _sc_f in "$USER_CERT_DIR"/*; do
      if [ -f "$_sc_f" ] && [ ! -L "$_sc_f" ]; then
        # A mark is staged only where no stock certificate has that name:
        # without a file there, Android would not look at the next number.
        user_mark "$_sc_f" && [ -f "$CERT_STAGE/${_sc_f##*/}" ] && continue
        cp -f "$_sc_f" "$CERT_STAGE"/ 2>/dev/null
      elif [ -e "$_sc_f" ] || [ -L "$_sc_f" ]; then
        log_warn "User cert '${_sc_f##*/}' is not a regular file - skipped"
      fi
    done
    unset _sc_f
    log_debug "User certs staged: $(count_files "$USER_CERT_DIR")"
  else
    log_debug "No user certificates present"
  fi

  copy_custom_certs "$CERT_STAGE"

  # Checked before the exclusion rules, which may drop any of these on purpose.
  # A failed stage is removed, so a half-built set is never taken for the
  # real one (STAGE_CERTS in --status counts it).
  if ! dir_has_files "$CERT_STAGE"; then
    log_error "Staging failed: no certificates staged"
    rm -rf "$CERT_STAGE" 2>/dev/null
    unset _sc_src
    return 1
  fi
  if ! _sc_bad=$(sizes_match "$CERT_STAGE" "$_sc_src" "$USER_CERT_DIR" "$CUSTOM_CERT_DIR"); then
    log_error "Staging failed: $(printf '%s\n' "$_sc_bad" | head -n 1) was not copied whole (is /data full?)"
    rm -rf "$CERT_STAGE" 2>/dev/null
    unset _sc_src _sc_bad
    return 1
  fi
  unset _sc_bad

  if ! remove_conflicting_certs "$CERT_STAGE" "$_sc_src"; then
    rm -rf "$CERT_STAGE" 2>/dev/null
    unset _sc_src
    return 1
  fi
  unset _sc_src

  log_info "Staged $(count_files "$CERT_STAGE") certificates"
  return 0
}

# ── Copy into the live store ──────────────────────────────────────────────────
# store_fill <store> - copies the stage into <store> and prints the files that
# did not arrive whole (rc 1). Only what is missing from <store> or differs in
# size or content is copied: a copy that fails on a full tmpfs then never
# touches a stock certificate apps already trust.
# _sf_one <name> - copies one stage file into $_sf_store if it is needed.
_sf_one() {
  _sf_f="$CERT_STAGE/$1"
  [ -f "$_sf_f" ] || return 0
  case "$_sf_nl$_sf_need$_sf_nl" in
    *"$_sf_nl$1$_sf_nl"*) ;;
    *)
      cmp -s "$_sf_f" "$_sf_store/$1" 2>/dev/null
      _sf_cmp=$?
      [ "$_sf_cmp" = 0 ] && return 0
      # Not only user/custom names: a removed one can have left its own
      # content, of the same size, under a stock certificate's name. Such
      # a name is copied only when cmp found other content (rc 1).
      [ "$_sf_cmp" = 1 ] || [ -f "$USER_CERT_DIR/$1" ] || [ -f "$CUSTOM_CERT_DIR/$1" ] || return 0
      ;;
  esac
  cp -f "$_sf_f" "$_sf_store"/ 2>/dev/null
}
store_fill() {
  _sf_store="$1"
  if ! dir_has_files "$_sf_store"; then
    cp -f "$CERT_STAGE"/* "$_sf_store"/ 2>/dev/null
  else
    _sf_need=$(sizes_match "$_sf_store" "$CERT_STAGE")
    _sf_nl='
'
    # Only names whose content may differ get the cmp above: one md5sum per
    # dir and one awk, instead of a cmp for each of ~150 certificates (150
    # program starts cost ~3 s on the phone). The first line is the number
    # of stage files hashed; none hashed (or no md5sum/awk) means every name.
    _sf_cand=""
    if [ -n "$CMD_MD5SUM" ] && [ -n "$CMD_AWK" ]; then
      _sf_cand=$({
        $CMD_MD5SUM "$CERT_STAGE"/* 2>/dev/null
        echo '--'
        $CMD_MD5SUM "$_sf_store"/* 2>/dev/null
      } | $CMD_AWK '
        $0 == "--" { st = 1; next }
        # "<32 hex digits>  <path>": by position, a name can hold blanks.
        { n = substr($0, 35); sub(/.*\//, "", n); m = substr($0, 1, 32) }
        !st { h[n] = m; c++; next }
        { s[n] = m }
        END {
          print c + 0
          for (n in h) if (!(n in s) || s[n] != h[n]) print n
        }')
    fi
    _sf_cnt="${_sf_cand%%"$_sf_nl"*}"
    case "$_sf_cand" in
      *"$_sf_nl"*) _sf_cand="${_sf_cand#*"$_sf_nl"}" ;;
      *) _sf_cand="" ;;
    esac
    if [ -z "$_sf_cnt" ] || [ "$_sf_cnt" = 0 ]; then
      for _sf_f in "$CERT_STAGE"/*; do
        _sf_one "${_sf_f##*/}"
      done
    else
      printf '%s\n' "$_sf_cand" | while IFS= read -r _sf_n; do
        [ -n "$_sf_n" ] && _sf_one "$_sf_n"
      done
    fi
  fi
  _sf_bad=$(sizes_match "$_sf_store" "$CERT_STAGE")
  _sf_rc=$?
  if [ "$_sf_rc" -ne 0 ]; then
    # Every such name was copied by this run; a cut file is no certificate,
    # and left in place it would count as trusted in --status.
    printf '%s\n' "$_sf_bad" | while IFS= read -r _sf_n; do
      [ -n "$_sf_n" ] && rm -f "$_sf_store/$_sf_n" 2>/dev/null
    done
    printf '%s\n' "$_sf_bad" | head -n 1
  fi
  unset _sf_store _sf_f _sf_n _sf_need _sf_nl _sf_bad _sf_cmp _sf_cand _sf_cnt
  return "$_sf_rc"
}

# ── Verification ──────────────────────────────────────────────────────────────
# Every user certificate must be visible in the live store, and the store must
# not be smaller than the base system set. Without this the module used to
# report success even when every single mount had failed.
# On Android 14+ an overlay missing in a zygote or in system_server is mounted
# there first (ns_heal); refreshing the files alone never reached it.
verify_inject() {
  _vi_store=$(trust_store_dir)
  _vi_want=$(count_files "$CERT_STAGE")
  _vi_have=$(count_files "$_vi_store")
  _vi_users=0
  _vi_found=0

  if [ -d "$USER_CERT_DIR" ]; then
    for _vi_f in "$USER_CERT_DIR"/*; do
      [ -f "$_vi_f" ] && ! user_mark "$_vi_f" || continue
      # Certificates dropped by an exclusion rule are absent from the stage on
      # purpose - they must not count as a verification failure.
      [ -f "$CERT_STAGE/${_vi_f##*/}" ] || continue
      _vi_users=$((_vi_users + 1))
      [ -f "$_vi_store/${_vi_f##*/}" ] && _vi_found=$((_vi_found + 1))
    done
  fi

  # Custom certificates get the same check. Before v4 they were not verified
  # at all, so one that never reached the store still reported "Verify OK".
  _vi_cust=0
  _vi_cfound=0
  if [ -d "$CUSTOM_CERT_DIR" ]; then
    for _vi_f in "$CUSTOM_CERT_DIR"/*; do
      [ -f "$_vi_f" ] || continue
      [ -f "$CERT_STAGE/${_vi_f##*/}" ] || continue
      _vi_cust=$((_vi_cust + 1))
      [ -f "$_vi_store/${_vi_f##*/}" ] && _vi_cfound=$((_vi_cfound + 1))
    done
  fi
  _vi_ctext=""
  [ "$_vi_cust" -gt 0 ] && _vi_ctext=", $_vi_cfound/$_vi_cust custom certs trusted"

  # Android 14+: apps are forked from the zygotes, so the overlay must be a
  # mount point in their namespaces too. The caller's namespace alone proves
  # nothing: a bind that missed zygote64 still looked like "Verify OK" here.
  # system_server is forked once per boot and is not replaced like an app, so
  # it is looked at as well. Missing only there is a warning, not a failure:
  # the apps have the certificates, and only a restart can help it then.
  _vi_zmiss=""
  if [ "$SDK" -ge 34 ]; then
    _vi_z=$(pids_without_overlay zygote zygote64 system_server)
    if [ -n "$_vi_z" ]; then
      ns_heal "$_vi_z"
      _vi_zmiss=$(pids_without_overlay zygote zygote64)
      _vi_z=$(pids_without_overlay system_server)
      [ -n "$_vi_z" ] &&
        log_warn "system_server (pid $_vi_z) still uses the stock trust store - restart the phone"
    fi
    [ -n "$_vi_zmiss" ] && _vi_ctext="$_vi_ctext, no overlay in zygote pid $_vi_zmiss"
  fi

  if [ "$_vi_want" -gt 0 ] && [ "$_vi_have" -ge "$_vi_want" ] && [ -z "$_vi_zmiss" ] &&
    [ "$_vi_found" -eq "$_vi_users" ] && [ "$_vi_cfound" -eq "$_vi_cust" ]; then
    log_info "Verify OK - $_vi_have certs live, $_vi_found/$_vi_users user certs trusted$_vi_ctext"
    write_stats "INJECT_OK=1" "INJECT_COUNT=$_vi_have" "LAST_INJECT=$(date +%s)"
    if [ -n "${SYNC_STATE:-}" ]; then
      { printf '%s\n' "$SYNC_STATE" >"$SYNC_STATE_FILE.tmp.$$"; } 2>/dev/null &&
        mv -f "$SYNC_STATE_FILE.tmp.$$" "$SYNC_STATE_FILE" 2>/dev/null ||
        rm -f "$SYNC_STATE_FILE.tmp.$$" 2>/dev/null
    fi
    unset _vi_store _vi_want _vi_have _vi_users _vi_found _vi_f _vi_cust _vi_cfound _vi_ctext _vi_z _vi_zmiss
    return 0
  fi

  log_error "Verify FAILED - staged $_vi_want, live $_vi_have, user certs trusted $_vi_found/$_vi_users$_vi_ctext"
  write_stats "INJECT_OK=0" "INJECT_COUNT=$_vi_have" "LAST_INJECT=$(date +%s)"
  unset _vi_store _vi_want _vi_have _vi_users _vi_found _vi_f _vi_cust _vi_cfound _vi_ctext _vi_z _vi_zmiss
  return 1
}

# mount_tmpfs <dir> - a tmpfs that is 0755 from the start: the default 1777
# would let any uid add a file until fix_permissions runs. A mount that
# refuses the option gets the plain call, made 0755 before anything is copied
# in. It must then be empty: until the chmod any uid could add a file. One
# that cannot be made 0755 or is not empty is unmounted again and the mount
# counts as failed.
mount_tmpfs() {
  mount -t tmpfs -o mode=0755 tmpfs "$1" 2>/dev/null && return 0
  mount -t tmpfs tmpfs "$1" 2>/dev/null || return 1
  chmod 0755 "$1" 2>/dev/null && ! dir_has_files "$1" && return 0
  # A writer may hold a file there open: a busy tmpfs goes lazily.
  umount "$1" 2>/dev/null || umount -l "$1" 2>/dev/null
  return 1
}

# ── Android <= 13: tmpfs over /system/etc/security/cacerts ────────────────────
inject_low() {
  _il_ctx=$(read_selinux_context "$SYSTEM_CERT_DIR")
  if ! stage_certs; then
    log_error "Nothing mounted - the trust store is left as it is"
    write_stats "INJECT_OK=0"
    unset _il_ctx
    return 1
  fi

  _il_new=0
  if ! is_mounted "$SYSTEM_CERT_DIR"; then
    if ! mount_tmpfs "$SYSTEM_CERT_DIR"; then
      log_error "Failed to mount tmpfs on $SYSTEM_CERT_DIR"
      write_stats "INJECT_OK=0"
      unset _il_ctx _il_new
      return 1
    fi
    _il_new=1
    log_info "tmpfs mounted on $SYSTEM_CERT_DIR"
  else
    log_debug "tmpfs already present on $SYSTEM_CERT_DIR - refreshing contents"
  fi

  if ! _il_bad=$(store_fill "$SYSTEM_CERT_DIR"); then
    log_error "Copy into $SYSTEM_CERT_DIR incomplete: $_il_bad (is the tmpfs full?)"
    # A tmpfs this run mounted goes again, so the stock store shows; stock
    # files in one that was already there were left untouched.
    if [ "$_il_new" = 1 ] && umount "$SYSTEM_CERT_DIR" 2>/dev/null; then
      log_warn "tmpfs removed again - the stock trust store is back"
    fi
    write_stats "INJECT_OK=0"
    unset _il_ctx _il_new _il_bad
    return 1
  fi
  fix_permissions "$SYSTEM_CERT_DIR"
  apply_selinux_context "$_il_ctx" "$SYSTEM_CERT_DIR"

  unset _il_ctx _il_new _il_bad
  verify_inject
}

# ── Android >= 14: bind mount over the conscrypt APEX cacerts ─────────────────
unmount_apex_overlay() {
  _ua_ver="$1"
  _ua_i=0
  while is_mounted "$APEX_CONSCRYPT_DIR" && [ "$_ua_i" -lt 10 ]; do
    umount "$APEX_CONSCRYPT_DIR" 2>/dev/null || umount -l "$APEX_CONSCRYPT_DIR" 2>/dev/null || break
    _ua_i=$((_ua_i + 1))
  done
  if [ -n "$_ua_ver" ]; then
    _ua_i=0
    while is_mounted "$_ua_ver/cacerts" && [ "$_ua_i" -lt 10 ]; do
      umount "$_ua_ver/cacerts" 2>/dev/null || umount -l "$_ua_ver/cacerts" 2>/dev/null || break
      _ua_i=$((_ua_i + 1))
    done
  fi
  # Drop stale binds inside the init, zygote and app namespaces too,
  # otherwise every re-inject stacks another mount on top of the previous one.
  # One nsenter per namespace that has one of them, NS_JOBS at a time.
  if [ -n "$CMD_NSENTER" ]; then
    _ua_ns=$(ns_pids)
    _ua_vd=""
    [ -n "$_ua_ver" ] && _ua_vd="$_ua_ver/cacerts"
    # shellcheck disable=SC2086 # pid lists are split on purpose
    _ua_todo=" $(pids_with_mount "$APEX_CONSCRYPT_DIR" $_ua_ns | tr '\n' ' ') "
    if [ -n "$_ua_vd" ]; then
      # shellcheck disable=SC2086
      for _ua_pid in $(pids_with_mount "$_ua_vd" $_ua_ns); do
        case "$_ua_todo" in *" $_ua_pid "*) ;; *) _ua_todo="$_ua_todo$_ua_pid " ;; esac
      done
    fi
    ns_run "$LOCK_DIR/ns_unmount.$$" "$_ua_todo" ns_unmount_all "$APEX_CONSCRYPT_DIR" "$_ua_vd"
    rm -f "$LOCK_DIR/ns_unmount.$$"
  fi
  unset _ua_ver _ua_i _ua_pid _ua_ns _ua_vd _ua_todo
  return 0
}

# Run inside a namespace by ns_unmount_all: every mount on each given dir
# goes. Checks read /proc/self/mountinfo with shell builtins, so a namespace
# costs one nsenter, one sh and one umount per mount.
NS_UMOUNT_SH='has() {
  while IFS= read -r l; do
    case "$l" in *" $1 "*) return 0 ;; esac
  done </proc/self/mountinfo
  return 1
}
for d in "$@"; do
  [ -n "$d" ] || continue
  i=0
  while [ "$i" -lt 5 ] && has "$d"; do
    umount "$d" 2>/dev/null || umount -l "$d" 2>/dev/null || break
    i=$((i + 1))
  done
done
exit 0'

# ns_unmount_all <pid> <dir>... - removes every mount on the dirs in that namespace.
ns_unmount_all() {
  _nx_p="$1"
  shift
  $CMD_NSENTER --mount="$PROC_DIR/$_nx_p/ns/mnt" -- /system/bin/sh -c "$NS_UMOUNT_SH" tucu "$@" 2>/dev/null
}

# ns_trim <pid> <dir> - drops stacked mounts on <dir> down to one.
ns_trim() {
  _nt_i=0
  while [ "$(grep -c -F " $2 " "$PROC_DIR/$1/mountinfo" 2>/dev/null)" -gt 1 ] 2>/dev/null &&
    [ "$_nt_i" -lt 5 ]; do
    $CMD_NSENTER --mount="$PROC_DIR/$1/ns/mnt" -- umount "$2" 2>/dev/null || break
    _nt_i=$((_nt_i + 1))
  done
  unset _nt_i
  return 0
}

# ns_unmount <pid> <dir> - removes every mount on <dir> in that namespace.
ns_unmount() {
  _nu_i=0
  while ns_has_mount "$1" "$2" && [ "$_nu_i" -lt 5 ]; do
    $CMD_NSENTER --mount="$PROC_DIR/$1/ns/mnt" -- umount "$2" 2>/dev/null ||
      $CMD_NSENTER --mount="$PROC_DIR/$1/ns/mnt" -- umount -l "$2" 2>/dev/null || break
    _nu_i=$((_nu_i + 1))
  done
  unset _nu_i
  return 0
}

# ns_bind <pid> <probe> [versioned dir] - binds $TEMP_MOUNT onto the trust
# store (and the versioned APEX path, if given and present) in that namespace,
# with one nsenter. Only if the namespace sees the new set at $TEMP_MOUNT
# (<probe> is one of its files): a namespace without the staging tmpfs would
# get an empty dir bound over its trust store. rc 0 bound, 1 failed or not
# visible. The caller skips namespaces that already have the overlay.
ns_bind() {
  $CMD_NSENTER --mount="$PROC_DIR/$1/ns/mnt" -- /system/bin/sh -c \
    '[ -f "$1/$3" ] && mount --bind "$1" "$2" || exit 1
     [ -n "$4" ] && [ -d "$4" ] && mount --bind "$1" "$4"
     exit 0' tuc "$TEMP_MOUNT" "$APEX_CONSCRYPT_DIR" "$2" "$3" 2>/dev/null
}

# pids_without_overlay <argv0>... - those processes that do not see the
# overlay, on one line. One that has just exited is left out.
pids_without_overlay() {
  _po_l=""
  for _po_p in $(argv0_pids "$@"); do
    ns_has_mount "$_po_p" "$APEX_CONSCRYPT_DIR" && continue
    [ -f "$PROC_DIR/$_po_p/mountinfo" ] && _po_l="$_po_l $_po_p"
  done
  printf '%s' "${_po_l# }"
  unset _po_l _po_p
}

# ns_bind_missing <versioned dir or ""> - binds $TEMP_MOUNT in every namespace
# of init, the zygotes and their children that has no overlay yet, and trims
# stacked mounts. Sets NB_OK (bound now), NB_HAD (had it) and NB_FAIL.
ns_bind_missing() {
  NB_OK=0
  NB_HAD=0
  NB_FAIL=0
  _nb_probe=""
  for _nb_f in "$TEMP_MOUNT"/*; do
    [ -f "$_nb_f" ] && { _nb_probe="${_nb_f##*/}"; break; }
  done
  _nb_ns=$(ns_pids)
  # Already a mount point there: by propagation, or bound before.
  # shellcheck disable=SC2086 # the pid list is split on purpose
  _nb_has=" $(pids_with_mount "$APEX_CONSCRYPT_DIR" $_nb_ns | tr '\n' ' ') "
  _nb_todo=""
  for _nb_pid in $_nb_ns; do
    case "$_nb_has" in
      *" $_nb_pid "*) NB_HAD=$((NB_HAD + 1)) ;;
      *) _nb_todo="$_nb_todo $_nb_pid" ;;
    esac
  done
  if [ -n "$_nb_todo" ]; then
    _nb_res="$LOCK_DIR/ns_bind.$$"
    ns_run "$_nb_res" "$_nb_todo" ns_bind "$_nb_probe" "$1"
    while read -r _nb_pid _nb_rc; do
      if [ "$_nb_rc" = 0 ]; then
        NB_OK=$((NB_OK + 1))
      else
        NB_FAIL=$((NB_FAIL + 1))
        log_debug "namespace bind failed for pid $_nb_pid"
      fi
    done <"$_nb_res"
    rm -f "$_nb_res"
  fi
  # Safety net: a bind can still propagate into a namespace handled before
  # it. One grep counts the mounts everywhere; only a stacked one is fixed.
  for _nb_d in "$APEX_CONSCRYPT_DIR" $1; do
    # shellcheck disable=SC2086 # the pid list is split on purpose
    for _nb_pid in $(pids_with_stacked_mount "$_nb_d" $_nb_ns); do
      log_debug "stacked mount on $_nb_d in pid $_nb_pid - trimmed"
      ns_trim "$_nb_pid" "$_nb_d"
    done
  done
  unset _nb_probe _nb_f _nb_ns _nb_has _nb_todo _nb_pid _nb_res _nb_rc _nb_d
  return 0
}

# apex_versioned_dir - the /apex/com.android.conscrypt@<n> dir, if any.
apex_versioned_dir() {
  for _av_d in "${APEX_CONSCRYPT_DIR%/cacerts}"@*; do
    [ -d "$_av_d" ] || continue
    printf '%s' "$_av_d"
    break
  done
  unset _av_d
}

# ns_heal <pids> - the overlay is active here but these processes do not see
# it: the live store is shown at $TEMP_MOUNT once more and bound where it is
# missing. The active mounts are not touched. Never mounts a first overlay.
ns_heal() {
  [ -n "$CMD_NSENTER" ] && is_mounted "$APEX_CONSCRYPT_DIR" || return 1
  log_info "No overlay in pid $1 - mounting it there"
  release_temp_mount
  is_mounted "$TEMP_MOUNT" && return 1
  mkdir -p "$TEMP_MOUNT" 2>/dev/null
  if ! mount -o bind "$APEX_CONSCRYPT_DIR" "$TEMP_MOUNT" 2>/dev/null; then
    log_warn "The trust store could not be shown at $TEMP_MOUNT"
    rmdir "$TEMP_MOUNT" 2>/dev/null
    return 1
  fi
  _nh_v=$(apex_versioned_dir)
  [ -n "$_nh_v" ] && [ -d "$_nh_v/cacerts" ] && _nh_v="$_nh_v/cacerts" || _nh_v=""
  ns_bind_missing "$_nh_v"
  log_debug "namespace binds: $NB_OK new, $NB_HAD already there, $NB_FAIL failed"
  release_temp_mount
  unset _nh_v
  return 0
}

# Order: the new set is built and checked on its own tmpfs first; the active
# overlay is released only once that set is complete, so any failure up to
# that point leaves it in place. A bind that fails after the release leaves
# the stock store (nothing else is bound then); a restore bind of the old set
# would fail the same way, so none is tried.
inject_high() {
  if ! stage_certs; then
    log_error "Nothing mounted - the trust store is left as it is"
    write_stats "INJECT_OK=0"
    return 1
  fi
  fix_permissions "$CERT_STAGE"

  _ih_ver=$(apex_versioned_dir)
  log_debug "Versioned apex dir: ${_ih_ver:-none}"

  # A staging tmpfs left by an interrupted run would stay mounted under the
  # new one for good. It may be the very tmpfs bound over the trust store, so
  # nothing is ever deleted inside a mounted $TEMP_MOUNT.
  release_temp_mount
  if is_mounted "$TEMP_MOUNT"; then
    log_error "$TEMP_MOUNT cannot be released - the trust store is left as it is"
    write_stats "INJECT_OK=0"
    unset _ih_ver
    return 1
  fi
  rm -rf "$TEMP_MOUNT" 2>/dev/null
  mkdir -p "$TEMP_MOUNT" 2>/dev/null
  if ! mount_tmpfs "$TEMP_MOUNT"; then
    log_error "Failed to mount tmpfs on $TEMP_MOUNT - the trust store is left as it is"
    write_stats "INJECT_OK=0"
    unset _ih_ver
    return 1
  fi

  if ! _ih_bad=$(store_fill "$TEMP_MOUNT"); then
    log_error "New certificate set incomplete: $_ih_bad (is the tmpfs full?) - the trust store is left as it is"
    release_temp_mount
    write_stats "INJECT_OK=0"
    unset _ih_ver _ih_bad
    return 1
  fi
  fix_permissions "$TEMP_MOUNT"

  # The set is complete: swap. The label is read from the bare dir, after
  # the old overlay is gone.
  unmount_apex_overlay "$_ih_ver"
  apply_selinux_context "$(read_selinux_context "$APEX_CONSCRYPT_DIR")" "$TEMP_MOUNT"

  if mount -o bind "$TEMP_MOUNT" "$APEX_CONSCRYPT_DIR" 2>/dev/null; then
    log_debug "bind ok: $APEX_CONSCRYPT_DIR"
  else
    log_error "bind FAILED: $APEX_CONSCRYPT_DIR - the stock trust store is in place"
    release_temp_mount
    write_stats "INJECT_OK=0"
    unset _ih_ver _ih_bad
    return 1
  fi

  if [ -n "$_ih_ver" ] && [ -d "$_ih_ver/cacerts" ]; then
    if mount -o bind "$TEMP_MOUNT" "$_ih_ver/cacerts" 2>/dev/null; then
      log_debug "bind ok: $_ih_ver/cacerts"
    else
      log_warn "bind failed: $_ih_ver/cacerts"
    fi
  fi

  # init, the zygotes (found by argv0: zygote64's comm is "main" on HyperOS)
  # and the apps already running, each in its own mount namespace.
  if [ -n "$CMD_NSENTER" ]; then
    _ih_vdir=""
    [ -n "$_ih_ver" ] && [ -d "$_ih_ver/cacerts" ] && _ih_vdir="$_ih_ver/cacerts"
    ns_bind_missing "$_ih_vdir"
    _ih_ok=$NB_OK
    _ih_had=$NB_HAD
    # Once more: a process forked while the first list was worked off (at boot
    # that can be system_server) has left the zygote's namespace with the old
    # view and is in no list yet. What is forked from now on gets the overlay
    # from its zygote. This also tries a failed bind again.
    ns_bind_missing "$_ih_vdir"
    log_debug "namespace binds: $((_ih_ok + NB_OK)) new ($NB_OK in the second pass), $_ih_had already there, $NB_FAIL failed"
    [ "$NB_FAIL" -gt 0 ] &&
      log_warn "$NB_FAIL running process(es) could not get the new set; they see it once restarted"
    unset _ih_vdir _ih_ok _ih_had
  else
    log_warn "Skipping namespace binds - nsenter is unavailable on this device"
  fi

  # The tmpfs stays alive through the bind mounts; only its staging path goes,
  # here and where it propagated (init, zygotes). A plain umount can fail
  # there, so a lazy one follows.
  release_temp_mount

  unset _ih_ver _ih_bad
  verify_inject
}

# release_temp_mount - $TEMP_MOUNT unmounted everywhere it shows, dir removed.
release_temp_mount() {
  if [ -n "$CMD_NSENTER" ]; then
    for _rt_pid in 1 $(zygote_pids); do
      ns_unmount "$_rt_pid" "$TEMP_MOUNT"
    done
  fi
  _rt_i=0
  while is_mounted "$TEMP_MOUNT" && [ "$_rt_i" -lt 10 ]; do
    umount "$TEMP_MOUNT" 2>/dev/null || umount -l "$TEMP_MOUNT" 2>/dev/null || break
    _rt_i=$((_rt_i + 1))
  done
  is_mounted "$TEMP_MOUNT" && log_warn "$TEMP_MOUNT is still mounted"
  rmdir "$TEMP_MOUNT" 2>/dev/null
  unset _rt_pid _rt_i
  return 0
}

# ── Public entry points ───────────────────────────────────────────────────────
inject_full() {
  if [ "$SDK" -ge 34 ]; then
    inject_high
  else
    inject_low
  fi
}

# Refresh the contents of an already active overlay. Much cheaper and far safer
# than tearing the mounts down and rebuilding them.
sync_store() {
  _ss_store=$(trust_store_dir)

  if ! is_mounted "$_ss_store"; then
    log_warn "Trust store is not overlaid - running a full inject instead"
    inject_full
    return $?
  fi

  if ! stage_certs; then
    log_error "Sync skipped - the trust store is left as it is"
    write_stats "INJECT_OK=0"
    unset _ss_store
    return 1
  fi

  # New and changed certificates first; stock ones already live are kept.
  if ! _ss_bad=$(store_fill "$_ss_store"); then
    log_error "Sync incomplete: $_ss_bad did not reach $_ss_store whole (is the tmpfs full?) - stock certificates untouched"
    write_stats "INJECT_OK=0"
    unset _ss_store _ss_bad
    return 1
  fi

  # Propagate deletions: anything in the live store that is no longer staged.
  for _ss_f in "$_ss_store"/*; do
    [ -f "$_ss_f" ] || continue
    [ -f "$CERT_STAGE/${_ss_f##*/}" ] && continue
    rm -f "$_ss_f" 2>/dev/null
    log_debug "Removed stale cert ${_ss_f##*/}"
  done

  fix_permissions "$_ss_store"
  if [ "$SDK" -le 33 ]; then
    apply_selinux_context "" "$_ss_store"
  else
    # As inject_high: the files get the store dir's own label (the one copied
    # from the stock dir at inject), not whatever a new file inherited.
    apply_selinux_context "$(read_selinux_context "$_ss_store")" "$_ss_store"
  fi

  unset _ss_store _ss_f _ss_bad
  verify_inject
}

# Live sync - sync_store plus counters, serialised against the watcher.
# Nothing automatic (watcher, poll loop) and no Force Sync injects while the
# bootloop guard is active: sync_store would escalate to inject_full.
do_live_sync() {
  if guard_blocked; then
    log_warn "Live sync skipped - the bootloop guard is active; Force Inject or service.sh --reset-fail lifts it"
    return 1
  fi
  if ! lock_acquire "$SYNC_LOCK" 20; then
    log_warn "Live sync skipped - another sync is still running"
    return 1
  fi

  log_info "Live sync started"
  sync_store
  _dls_rc=$?

  _dls_n=$(read_stat LIVESYNCS)
  case "$_dls_n" in
    '' | *[!0-9]*) _dls_n=0 ;;
  esac
  write_stats "LIVESYNCS=$((_dls_n + 1))" "LAST_SYNC=$(date +%s)"

  lock_release "$SYNC_LOCK"
  log_info "Live sync finished (rc=$_dls_rc)"
  unset _dls_n
  return $_dls_rc
}
