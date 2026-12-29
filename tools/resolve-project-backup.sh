#!/bin/bash
# resolve-project-backup.sh — scheduled external redundancy for the DaVinci Resolve
# project library.
#
# Source:      ~/Library/Application Support/Blackmagic Design/DaVinci Resolve/
#              Resolve Project Library/   (~10 MB — project DATABASES only; media
#              lives on the volumes. The ChristmasSounds projects live under
#              Resolve Projects/Users/<profile>/Projects/ — confirmed 2026-12-18)
# Destination: $RESOLVE_BACKUP_DEST — a directory on the external media volume,
#              e.g. /Volumes/YourMedia/DaVinci Project Backups/Resolve Project
#              Library/ (placeholder convention; the REAL path lives in the
#              machine-local ~/.config/resolve-project-backup.conf — never
#              committed — and in AGENTS.md, which is private)
#
# Run by the OpenCode automation `resolve-library-backup` (hourly shell action —
# automation shell actions run in the opencode-service context, which HAS
# external-volume access). A bare LaunchAgent does NOT work: TCC blocks
# unattributed launchd processes from external volumes — measured 2026-12-18
# (EPERM on touch/rsync/ls for BOTH external volumes under a launchd /bin/sh
# agent, while ~/Library worked; the dht-server agent works only because it is
# an app-bundle binary — TCC attributes to the bundle). Do NOT re-mechanize
# this as a LaunchAgent.
# Log: ~/Library/Logs/resolve-project-backup.log
# Manage: the automation roster (OpenCode); run manually from any attributed
#         shell:  tools/resolve-project-backup.sh
#
# Design notes:
# - rsync -a WITHOUT --delete: files deleted source-side are RETAINED in the
#   backup (recovery-friendly — an accidental project deletion in Resolve
#   doesn't propagate).
# - Destination volume unmounted / not configured -> graceful SKIP (exit 0);
#   the hourly interval retries.
# - Change-detection gate (2026-12-29): after the quiescence gate, an
#   itemized dry-run predicts exactly what the real `rsync -a` would
#   transfer (size+mtime — no --checksum, so detection and copy stay in
#   parity). If no `>f` file lines appear, the library is unchanged since
#   the last backup (Resolve never opened, or opened without touching a
#   project DB) and the run SKIPs without the write pass. Directory-only
#   metadata changes (`cd`) do not count. If the dry-run itself errors,
#   fall through to the real rsync rather than risk skipping a needed copy.
# - mkdir-based lock (stale locks > 1 h are reclaimed).
# - CAVEAT: while Resolve runs, project DBs may be mid-write; a copy taken then
#   can be inconsistent and needs Resolve's integrity check on restore.
#   Resolve's own live-save/quit backups provide clean states; this job is
#   disaster redundancy, not a substitute for them.
set -uo pipefail

SRC="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Resolve Project Library"
LOCK="${TMPDIR:-/tmp}/resolve-project-backup.lock"

# destination: env override > machine-local conf > not configured (skip)
CONF="$HOME/.config/resolve-project-backup.conf"
if [ -z "${RESOLVE_BACKUP_DEST:-}" ] && [ -f "$CONF" ]; then
  . "$CONF"
fi
DEST="${RESOLVE_BACKUP_DEST:-}"

ts() { date "+%Y-%m-%dT%H:%M:%S%z"; }

if [ -z "$DEST" ]; then
  echo "$(ts) SKIP: destination not configured (set RESOLVE_BACKUP_DEST or $CONF)"
  exit 0
fi
VOL_ROOT=$(printf '%s' "$DEST" | cut -d/ -f1-3)
if [ ! -d "$VOL_ROOT" ]; then
  echo "$(ts) SKIP: destination volume not mounted ($VOL_ROOT)"
  exit 0
fi
if [ ! -d "$SRC" ]; then
  echo "$(ts) FAIL: source library not found: $SRC"
  exit 1
fi

# quiescence gate (user requirement 2026-12-18): back up ONLY when DaVinci Resolve
# is closed — while the app runs, the project DBs may be mid-write (live-save); a
# closed app means a committed, consistent state (Resolve live-saves, so closing
# persists everything). FAIL-CLOSED: if the process check itself errors, defer
# rather than risk a mid-write copy.
pgrep -f "DaVinci Resolve.app/Contents/MacOS/Resolve" >/dev/null 2>&1
pgrep_rc=$?
if [ "$pgrep_rc" -eq 0 ]; then
  echo "$(ts) SKIP: DaVinci Resolve is running — project DBs may be mid-write; deferred to the next run (for an immediate backup, run this script right after closing Resolve)"
  exit 0
elif [ "$pgrep_rc" -gt 1 ]; then
  echo "$(ts) SKIP: Resolve process check failed (pgrep rc=$pgrep_rc) — fail-closed, deferring"
  exit 0
fi

# lock (mkdir is atomic on APFS)
if ! mkdir "$LOCK" 2>/dev/null; then
  lock_age=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || echo 0) ))
  if [ "$lock_age" -lt 3600 ]; then
    echo "$(ts) SKIP: another backup run is in progress"
    exit 0
  fi
  rmdir "$LOCK" 2>/dev/null
  mkdir "$LOCK" 2>/dev/null || { echo "$(ts) SKIP: lock held (stale)"; exit 0; }
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# change-detection gate (read-only dry-run; see design notes). Only `>f`
# lines mean a file would actually transfer; `cd` dir-metadata lines do not.
# Dry-run failure falls through to the real rsync — never skip on a
# detection error.
dry_list="${TMPDIR:-/tmp}/resolve-project-backup.dry.$$"
if rsync -a --dry-run --itemize-changes --out-format='%i %n' "$SRC/" "$DEST/Resolve Project Library/" >"$dry_list" 2>/dev/null; then
  if ! grep -q '^>f' "$dry_list"; then
    rm -f "$dry_list"
    echo "$(ts) SKIP: no changes — project library unchanged since last backup (dry-run: 0 files would transfer)"
    exit 0
  fi
fi
rm -f "$dry_list"

mkdir -p "$DEST/Resolve Project Library"
echo "$(ts) START: Resolve project library -> $DEST"

if rsync -a --stats "$SRC/" "$DEST/Resolve Project Library/"; then
  echo "$(ts) OK: backup complete"
  exit 0
else
  rc=$?
  echo "$(ts) FAIL: rsync exited $rc"
  exit 1
fi
