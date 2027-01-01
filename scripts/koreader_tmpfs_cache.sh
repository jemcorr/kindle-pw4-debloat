#!/bin/sh
# Mounts KOReader's disposable hot cache (/mnt/us/koreader/cache) on a
# 24 MiB tmpfs-backed bind mount, avoiding the ~400x FUSE write penalty.
#
# Scope safety:
#   - Only /mnt/us/koreader/cache is bind-mounted.
#   - Book sidecar .sdr directories and settings/statistics.sqlite3 stay on
#     /mnt/us untouched. Losing the tmpfs cache on sudden power-off is safe;
#     KOReader regenerates cache entries.
#
# Usage:
#   koreader_tmpfs_cache.sh mount     # before starting KOReader
#   koreader_tmpfs_cache.sh unmount   # after KOReader exits (syncs cache back)
#   koreader_tmpfs_cache.sh status
#
# Optional: pass --force to unmount while luajit/KOReader is still running
# (not recommended; cache writes may race during sync-back).

set -u

CACHE_DIR="/mnt/us/koreader/cache"
TMP_DIR="/var/tmp/koreader_cache"
TMPFS_SIZE="96m"

PROG="${0##*/}"

die() {
  echo "$PROG: error: $*" >&2
  exit 1
}

log() {
  echo "$PROG: $*"
}

is_mounted() {
  awk -v p="$1" '$2 == p { found = 1 } END { exit(found ? 0 : 1) }' /proc/mounts 2>/dev/null
}

require_root() {
  [ "$(id -u 2>/dev/null)" = "0" ] || die "must be run as root"
}

koreader_running() {
  if command -v pidof >/dev/null 2>&1; then
    pidof luajit >/dev/null 2>&1
  else
    ps 2>/dev/null | grep -q '[l]uajit'
  fi
}

dir_size() {
  sz=$(du -sh "$1" 2>/dev/null | awk '{print $1; exit}')
  [ -n "${sz:-}" ] || sz="unknown"
  echo "$sz"
}

check_paths() {
  [ "$CACHE_DIR" = "/mnt/us/koreader/cache" ] || die "refusing unexpected cache path: $CACHE_DIR"
  [ "$TMP_DIR" = "/var/tmp/koreader_cache" ] || die "refusing unexpected tmp path: $TMP_DIR"
}

ensure_cache_dir() {
  [ -d /mnt/us/koreader ] || die "/mnt/us/koreader not found (is /mnt/us mounted?)"
  [ -d "$CACHE_DIR" ] || mkdir -p "$CACHE_DIR" || die "cannot create $CACHE_DIR"
}

mount_cache() {
  require_root
  check_paths

  if is_mounted "$CACHE_DIR" && is_mounted "$TMP_DIR"; then
    log "already mounted: $CACHE_DIR -> $TMP_DIR"
    show_status
    return 0
  fi
  if is_mounted "$TMP_DIR"; then
    die "$TMP_DIR is already mounted but $CACHE_DIR is not; run '$PROG unmount' first"
  fi
  if is_mounted "$CACHE_DIR"; then
    die "$CACHE_DIR is already mounted from another source; refusing"
  fi

  ensure_cache_dir

  [ -d "$TMP_DIR" ] || mkdir -p "$TMP_DIR" || die "cannot create $TMP_DIR"

  mount -t tmpfs -o "size=${TMPFS_SIZE},mode=0755" tmpfs "$TMP_DIR" \
    || { rmdir "$TMP_DIR" 2>/dev/null; die "failed to mount tmpfs on $TMP_DIR"; }
  is_mounted "$TMP_DIR" || { umount "$TMP_DIR" 2>/dev/null; rmdir "$TMP_DIR" 2>/dev/null; die "tmpfs mount did not appear in /proc/mounts"; }

  # Preload existing cache into tmpfs if it fits comfortably (skip huge caches).
  preload_kb=$(du -sk "$CACHE_DIR" 2>/dev/null | awk '{print $1; exit}')
  preload_kb="${preload_kb:-0}"
  if [ -n "$(ls -A "$CACHE_DIR" 2>/dev/null)" ]; then
    if [ "$preload_kb" -gt 73728 ] 2>/dev/null; then
      log "existing cache is ${preload_kb} KiB; skipping preload for ${TMPFS_SIZE} tmpfs cap"
    else
      if ! cp -a "$CACHE_DIR/." "$TMP_DIR/" 2>/dev/null; then
        cp -R "$CACHE_DIR/." "$TMP_DIR/" 2>/dev/null \
          || log "warning: could not fully preload existing cache; continuing"
      fi
    fi
  fi

  if ! mount --bind "$TMP_DIR" "$CACHE_DIR" 2>/dev/null; then
    if ! mount -o bind "$TMP_DIR" "$CACHE_DIR" 2>/dev/null; then
      umount "$TMP_DIR" 2>/dev/null
      rmdir "$TMP_DIR" 2>/dev/null
      die "failed to bind-mount $TMP_DIR onto $CACHE_DIR"
    fi
  fi

  if ! is_mounted "$CACHE_DIR"; then
    umount "$CACHE_DIR" 2>/dev/null
    umount "$TMP_DIR" 2>/dev/null
    rmdir "$TMP_DIR" 2>/dev/null
    die "bind mount did not appear in /proc/mounts"
  fi

  log "mounted tmpfs cache: $CACHE_DIR -> $TMP_DIR (cap $TMPFS_SIZE)"
}

unmount_cache() {
  require_root
  check_paths
  force="${1:-}"

  if ! is_mounted "$CACHE_DIR" && ! is_mounted "$TMP_DIR"; then
    log "not mounted"
    [ -d "$TMP_DIR" ] && rmdir "$TMP_DIR" 2>/dev/null
    return 0
  fi

  if [ "$force" != "--force" ] && koreader_running; then
    die "KOReader (luajit) is running; exit it first or pass --force"
  fi

  if is_mounted "$CACHE_DIR"; then
    umount "$CACHE_DIR" || die "failed to unmount $CACHE_DIR (busy?)"
  fi

  if is_mounted "$TMP_DIR"; then
    if [ -d "$CACHE_DIR" ]; then
      if [ -n "$(ls -A "$TMP_DIR" 2>/dev/null)" ]; then
        if ! cp -a "$TMP_DIR/." "$CACHE_DIR/" 2>/dev/null; then
          cp -R "$TMP_DIR/." "$CACHE_DIR/" 2>/dev/null \
            || log "warning: could not fully sync cache back to $CACHE_DIR"
        fi
      fi
    else
      log "warning: $CACHE_DIR missing; skipping cache sync-back"
    fi
    sync 2>/dev/null || true
    umount "$TMP_DIR" || die "failed to unmount tmpfs $TMP_DIR"
  fi

  rmdir "$TMP_DIR" 2>/dev/null || true
  log "unmounted tmpfs cache (persistent cache synced to $CACHE_DIR)"
}

show_status() {
  echo "cache_dir: $CACHE_DIR"
  echo "tmp_dir: $TMP_DIR (tmpfs cap: $TMPFS_SIZE)"

  if is_mounted "$TMP_DIR"; then
    echo "tmpfs_mount: mounted ($(awk -v p="$TMP_DIR" '$2 == p { print $3 " " $4; exit }' /proc/mounts 2>/dev/null))"
  else
    echo "tmpfs_mount: not mounted"
  fi

  if is_mounted "$CACHE_DIR"; then
    echo "cache_bind_mount: mounted"
  else
    echo "cache_bind_mount: not mounted"
  fi

  if [ -d "$TMP_DIR" ]; then
    echo "tmpfs_usage: $(dir_size "$TMP_DIR")"
  else
    echo "tmpfs_usage: absent"
  fi

  if [ -d "$CACHE_DIR" ]; then
    echo "cache_usage: $(dir_size "$CACHE_DIR")"
  else
    echo "cache_usage: absent"
  fi

  if koreader_running; then
    echo "koreader: running"
  else
    echo "koreader: not running"
  fi
}

case "${1:-status}" in
  mount)
    mount_cache
    ;;
  unmount|umount)
    unmount_cache "${2:-}"
    ;;
  status)
    show_status
    ;;
  *)
    echo "Usage: $0 <mount|unmount|status>" >&2
    exit 2
    ;;
esac
