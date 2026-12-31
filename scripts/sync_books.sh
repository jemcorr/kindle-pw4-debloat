#!/usr/bin/env bash
# sync_books.sh — wireless book push, listing, and KOReader backup for Kindle PW4.
# Uses tar-over-SSH only (no rsync on host or BusyBox device).
# Auto-detects SSH on port 2223 (boot-level recovery) then 2222 (KOReader).
set -euo pipefail

KINDLE_HOST="${KINDLE_HOST:-}"
KINDLE_USER="${KINDLE_USER:-root}"
BOOKS_DIR="/mnt/us/books"
KOREADER_DIR="/mnt/us/koreader"

KINDLE_KEY="${KINDLE_KEY:-}"
if [ -z "$KINDLE_KEY" ]; then
  for cand in "$HOME/.ssh/id_ed25519_kindle" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [ -r "$cand" ]; then KINDLE_KEY="$cand"; break; fi
  done
fi

SSH_OPTS=(
  -i "$KINDLE_KEY"
  -o BatchMode=yes
  -o ConnectTimeout=5
  -o StrictHostKeyChecking=accept-new
  -o LogLevel=ERROR
)

usage() {
  cat >&2 <<'EOF'
Usage:
  KINDLE_HOST=<kindle-ip> sync_books.sh push <local_file_or_dir> [remote_subdir]
  KINDLE_HOST=<kindle-ip> sync_books.sh ls [subdir]
  KINDLE_HOST=<kindle-ip> sync_books.sh pull-koreader-stats <local_dir>
EOF
  exit 2
}

# Single-quote a string for a remote POSIX/BusyBox shell.
shq() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

if [ $# -lt 1 ]; then usage; fi
case "$1" in
  push|ls|pull-koreader-stats) ;;
  *) usage ;;
esac

if [ -z "$KINDLE_HOST" ]; then
  echo "error: set KINDLE_HOST=<kindle-ip>" >&2
  usage
fi

if [ -z "$KINDLE_KEY" ] || [ ! -r "$KINDLE_KEY" ]; then
  echo "error: no readable SSH key found (set KINDLE_KEY=/path/to/key)" >&2
  exit 1
fi

KINDLE_PORT=""
for port in 2223 2222; do
  if ssh "${SSH_OPTS[@]}" -p "$port" "$KINDLE_USER@$KINDLE_HOST" true >/dev/null 2>&1; then
    KINDLE_PORT="$port"
    break
  fi
done
if [ -z "$KINDLE_PORT" ]; then
  echo "error: no SSH on $KINDLE_HOST ports 2223 or 2222" >&2
  exit 1
fi

kssh() {
  ssh "${SSH_OPTS[@]}" -p "$KINDLE_PORT" "$KINDLE_USER@$KINDLE_HOST" "$@"
}

case "$1" in
  push)
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    src="$2"
    sub="${3:-}"
    if [ ! -e "$src" ]; then
      echo "error: local path not found: $src" >&2
      exit 1
    fi
    parent="$(cd "$(dirname "$src")" && pwd)"
    base="$(basename "$src")"
    remote="$BOOKS_DIR"
    if [ -n "$sub" ]; then
      remote="$BOOKS_DIR/$sub"
    fi
    tar -C "$parent" -cf - -- "$base" | \
      kssh "mkdir -p $(shq "$remote") && tar -xf - -C $(shq "$remote")"
    echo "pushed $base -> $remote"
    ;;

  ls)
    [ $# -le 2 ] || usage
    sub="${2:-}"
    remote="$BOOKS_DIR"
    if [ -n "$sub" ]; then
      remote="$BOOKS_DIR/$sub"
    fi
    kssh "ls -la $(shq "$remote")"
    ;;

  pull-koreader-stats)
    [ $# -eq 2 ] || usage
    dest="$2"
    mkdir -p "$dest"

    stats_remote=""
    for cand in "$KOREADER_DIR/settings/statistics.sqlite3" "$KOREADER_DIR/statistics.sqlite3"; do
      if kssh "test -f $(shq "$cand")"; then
        stats_remote="$cand"
        break
      fi
    done
    if [ -n "$stats_remote" ]; then
      kssh "cat $(shq "$stats_remote")" > "$dest/statistics.sqlite3"
      echo "pulled $stats_remote -> $dest/statistics.sqlite3"
    else
      echo "warning: statistics.sqlite3 not found on Kindle" >&2
    fi

    settings_remote="$KOREADER_DIR/settings.reader.lua"
    if kssh "test -f $(shq "$settings_remote")"; then
      kssh "cat $(shq "$settings_remote")" > "$dest/settings.reader.lua"
      echo "pulled $settings_remote -> $dest/settings.reader.lua"
    else
      echo "warning: settings.reader.lua not found on Kindle" >&2
    fi

    sdr_list="$(kssh 'for base in /mnt/us/documents /mnt/us/books; do [ -d "$base" ] && find "$base" -maxdepth 4 -type d -name "*.sdr" 2>/dev/null; done' || true)"
    if [ -n "$sdr_list" ]; then
      mkdir -p "$dest/sdr"
      rel_args=""
      count=0
      while IFS= read -r d; do
        [ -n "$d" ] || continue
        rel="${d#/mnt/us/}"
        rel_args="$rel_args $(shq "$rel")"
        count=$((count + 1))
      done <<< "$sdr_list"
      kssh "tar -cf - -C /mnt/us$rel_args" | tar -xf - -C "$dest/sdr"
      echo "pulled $count .sdr directories -> $dest/sdr"
    else
      echo "no .sdr directories found on Kindle under /mnt/us/documents or /mnt/us/books"
    fi
    ;;
esac
