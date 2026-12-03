{
  writeShellApplication,
  lmdb,
  lsof,
  coreutils,
  gnused,
}:

writeShellApplication {
  name = "lmdb-compact";
  runtimeInputs = [
    lmdb
    lsof
    coreutils
    gnused
  ];

  text = ''
    set -euo pipefail

    usage() {
      cat <<'USAGE'
    Usage: sudo lmdb-compact [--no-backup] [--temp-dir DIR] <lmdb-environment-directory>

    Compact an offline LMDB environment with mdb_copy -c, verify its logical
    contents, then replace the environment directory. By default, staging is
    beside the source; --temp-dir selects another directory/filesystem.

    By default the original is retained as <environment>.precompact.<UTC timestamp>.
    --no-backup removes the original only after the staged copy verifies, then
    copies the compacted database back. This frees the original's space first;
    the source filesystem needs room for the compacted result, not both copies.
    The final copy is hash-checked too. If it fails, the staged verified copy
    is preserved in the temporary directory.
    USAGE
    }

    die() {
      echo "lmdb-compact: $*" >&2
      exit 1
    }

    no_backup=0
    temp_parent=""
    while (($#)); do
      case "$1" in
        -h|--help)
          usage
          exit 0
          ;;
        --no-backup)
          no_backup=1
          shift
          ;;
        --temp-dir)
          [[ $# -ge 2 ]] || { usage >&2; exit 2; }
          temp_parent=$2
          shift 2
          ;;
        --temp-dir=*)
          temp_parent=''${1#*=}
          shift
          ;;
        --)
          shift
          break
          ;;
        -* )
          die "unknown option: $1"
          ;;
        *)
          break
          ;;
      esac
    done
    [[ $# -eq 1 ]] || { usage >&2; exit 2; }
    [[ $EUID -eq 0 ]] || die "run as root (sudo) to check open files and preserve ownership"

    db=$(realpath -e -- "$1") || die "cannot resolve LMDB directory: $1"
    [[ -d "$db" ]] || die "not a directory: $db"
    [[ -f "$db/data.mdb" ]] || die "missing $db/data.mdb"
    [[ "$db" != / ]] || die "refusing to operate on /"

    parent=$(dirname -- "$db")
    name=$(basename -- "$db")
    if [[ -n "$temp_parent" ]]; then
      temp_parent=$(realpath -e -- "$temp_parent") || die "cannot resolve temporary directory"
      [[ -d "$temp_parent" && -w "$temp_parent" ]] || die "temporary path is not a writable directory: $temp_parent"
    else
      temp_parent=$parent
    fi
    open_pids=$(lsof -t "$db/data.mdb" "$db/lock.mdb" 2>/dev/null || true)
    [[ -z "$open_pids" ]] || die "LMDB files are open by PID(s): $open_pids; stop Garage and retry"

    echo "Environment: $db"
    df -h -- "$parent"
    if (( no_backup )); then
      confirmation="COMPACT WITHOUT BACKUP $name"
      echo "WARNING: the original environment will be removed after verification."
    else
      confirmation="COMPACT $name"
    fi
    read -r -p "Confirm Garage is stopped; type '$confirmation': " answer
    [[ "$answer" == "$confirmation" ]] || die "confirmation did not match"

    tmp=$(mktemp -d --tmpdir="$temp_parent" ".''${name}.compact.XXXXXXXX")
    source_removed=0
    cleanup() {
      if [[ -n "''${tmp:-}" && -d "$tmp" ]]; then
        if (( source_removed )); then
          echo "lmdb-compact: preserving verified compact copy at $tmp" >&2
        else
          rm -rf -- "$tmp"
        fi
      fi
    }
    trap cleanup EXIT

    echo "Compacting into temporary directory: $tmp"
    mdb_copy -c "$db" "$tmp"

    logical_hash() {
      # Ignore environment-specific settings; compare logical database records.
      mdb_dump -a "$1" | sed -E '/^(mapsize|mapaddr|maxreaders)=/d' | sha256sum | cut -d' ' -f1
    }
    echo "Verifying logical database contents (this may take a while)..."
    source_hash=$(logical_hash "$db")
    compact_hash=$(logical_hash "$tmp")
    [[ "$source_hash" == "$compact_hash" ]] || die "logical content hashes differ; original left untouched"
    echo "Verified identical logical contents: $source_hash"
    du -h -- "$db/data.mdb" "$tmp/data.mdb"

    chown --reference="$db" "$tmp"
    chmod --reference="$db" "$tmp"
    chown --reference="$db/data.mdb" "$tmp/data.mdb"
    chmod --reference="$db/data.mdb" "$tmp/data.mdb"
    # mdb_copy creates lock.mdb as the invoking user (typically root). Garage
    # opens LMDB as its unprivileged UID, so match lock.mdb to the data file,
    # which carries the environment's intended owner and access mode.
    [[ -f "$tmp/lock.mdb" ]] || die "compacted environment is missing lock.mdb; original left untouched"
    chown --reference="$db/data.mdb" "$tmp/lock.mdb"
    chmod --reference="$db/data.mdb" "$tmp/lock.mdb"

    if (( no_backup )); then
      echo "Removing original environment (no-backup mode)."
      rm -rf -- "$db"
      source_removed=1
      if ! cp -a -- "$tmp" "$db"; then
        die "replacement failed; verified compact copy remains at $tmp"
      fi
    else
      backup="$db.precompact.$(date -u +%Y%m%dT%H%M%SZ)"
      [[ ! -e "$backup" ]] || die "backup path already exists: $backup"
      mv -- "$db" "$backup"
      if ! cp -a -- "$tmp" "$db"; then
        rm -rf -- "$db"
        mv -- "$backup" "$db" || die "replacement and automatic rollback failed; original is at $backup"
        die "replacement failed; original restored"
      fi
      echo "Original retained at: $backup"
    fi

    echo "Verifying replacement database contents..."
    final_hash=$(logical_hash "$db")
    if [[ "$compact_hash" != "$final_hash" ]]; then
      if (( no_backup )); then
        rm -rf -- "$db"
        die "replacement hash mismatch; verified compact copy remains at $tmp"
      fi
      rm -rf -- "$db"
      mv -- "$backup" "$db" || die "replacement hash mismatch; original is at $backup"
      die "replacement hash mismatch; original restored"
    fi

    tmp=""
    sync
    echo "Compaction complete: $db"
  '';

  meta = {
    description = "Safely compact an offline LMDB environment and verify its contents";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
}
