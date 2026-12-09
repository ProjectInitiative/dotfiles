#!/usr/bin/env bash
# Conservative, dry-run-by-default migration of selected home data to the SLU Bcachefs subvolume.
# Deliberately uses an allowlist: sensitive, machine-specific, and review-needed trees are omitted.
set -euo pipefail

SRC=/home/kylepzak/
DEST=/mnt/slu-bcachefs/home/kylepzak
DEST_MOUNT=/mnt/slu-bcachefs
MODE_LABEL=--dry-run
RSYNC_MODE=(--dry-run)

case "${1:---dry-run}" in
  --dry-run) MODE_LABEL=--dry-run; RSYNC_MODE=(--dry-run) ;;
  --apply) MODE_LABEL=--apply; RSYNC_MODE=() ;;
  *) echo "Usage: $0 [--dry-run|--apply]" >&2; exit 2 ;;
esac

if [[ ${EUID} -ne 0 ]]; then
  echo "Run with sudo so rsync can preserve ownership, ACLs, and xattrs." >&2
  exit 1
fi
[[ -d "$SRC" ]] || { echo "Source missing: $SRC" >&2; exit 1; }
[[ -d "$DEST" ]] || { echo "Destination missing; refusing to create it: $DEST" >&2; exit 1; }

src_fs=$(findmnt -n -o FSTYPE -T "$SRC")
dst_fs=$(findmnt -n -o FSTYPE -T "$DEST")
src_dev=$(findmnt -n -o SOURCE -T "$SRC")
dst_dev=$(findmnt -n -o SOURCE -T "$DEST")
dst_mount=$(findmnt -n -o TARGET -T "$DEST")
[[ "$dst_fs" == bcachefs ]] || { echo "Destination is not Bcachefs (found $dst_fs); refusing." >&2; exit 1; }
[[ "$dst_mount" == "$DEST_MOUNT" ]] || { echo "Destination is not under the expected mount $DEST_MOUNT (found $dst_mount); refusing." >&2; exit 1; }
[[ "$src_dev" != "$dst_dev" ]] || { echo "Source and destination resolve to the same filesystem ($src_dev); refusing." >&2; exit 1; }
echo "Source:      $SRC ($src_fs, $src_dev)"
echo "Destination: $DEST/ ($dst_fs, $dst_dev)"
echo "Mode:        $MODE_LABEL"

# Globally omit generated caches/build outputs, including nested Rust target(s) directories.
# Place these before the top-level include rules so they also apply inside development projects.
EXCLUDES=(
  --exclude='.cache/' --exclude='.caches/' --exclude='cache/' --exclude='caches/'
  --exclude='target/' --exclude='targets/' --exclude='node_modules/'
  --exclude='build/' --exclude='dist/' --exclude='out/' --exclude='coverage/'
  --exclude='.next/' --exclude='.nuxt/' --exclude='.turbo/' --exclude='.svelte-kit/'
  --exclude='__pycache__/' --exclude='.pytest_cache/' --exclude='.mypy_cache/' --exclude='.ruff_cache/'
  --exclude='.tox/' --exclude='.nox/' --exclude='.venv/' --exclude='venv/'
  --exclude='.gradle/' --exclude='.npm/' --exclude='.pnpm-store/'
  --exclude='.yarn/cache/' --exclude='.bun/install/cache/'
  --exclude='.cargo/registry/' --exclude='.cargo/git/'
  --exclude='.DS_Store' --exclude='Thumbs.db' --exclude='*.pyc' --exclude='*.pyo'
  --exclude='*.swp' --exclude='*~' --exclude='result' --exclude='result-*'
  --exclude='.env' --exclude='.env.*' --exclude='id_rsa' --exclude='id_ed25519'
  --exclude='*.pem' --exclude='*.key' --exclude='*.p12' --exclude='*.pfx'
)

# Copy only these likely user-value trees. Downloads, VMs, app state, browser/mail profiles,
# credentials, toolchains, caches, dotfiles, and service backups are intentionally not included.
INCLUDES=(
  --include='/Documents/***'
  --include='/development/***'
  --include='/Desktop/***'
  --include='/Pictures/***'
  --include='/Music/***'
  --include='/Videos/***'
  --include='/Public/***'
)

rsync -aAXSx --numeric-ids --human-readable --itemize-changes --info=progress2 --stats \
  "${RSYNC_MODE[@]}" "${EXCLUDES[@]}" "${INCLUDES[@]}" --exclude='/***' \
  "$SRC" "$DEST/"
