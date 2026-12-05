#!/usr/bin/env bash
#
# Database backup for the Forgejo quadlet.
#
# Runs on the HOST, not inside a container: pg_dump lives in the forgejo-db
# image, so it is exec'd there. It connects over the container's local socket,
# which the postgres image trusts, so no password is involved.
#
# podman-auto-update.service Requires= the unit that runs this, so a failed
# backup blocks the unattended upgrade rather than letting it proceed blind.
#
# Scope is deliberately narrow: the database and app.ini. Repositories, LFS
# objects and attachments are plain files under data/; back those up from the
# host.
#
# This is upgrade insurance, living on the same host and storage as the data
# it protects. It is NOT disaster recovery.

set -euo pipefail

# The dump holds password hashes and tokens, app.ini the install secrets and
# the database password: keep everything this writes private.
umask 077

BACKUP_DIR="${BACKUP_DIR:-$HOME/storage/forgejo/backup}"
FORGEJO_DIR="${FORGEJO_DIR:-$HOME/storage/forgejo}"
DB_CONTAINER="${DB_CONTAINER:-forgejo-db}"
DB_NAME="${DB_NAME:-forgejo}"
DB_USER="${DB_USER:-forgejo}"
KEEP="${KEEP:-10}"

stamp="$(date +%Y%m%d-%H%M%S)"
dest="$BACKUP_DIR/$stamp"

mkdir -p "$dest"

# Clean up a half-written backup rather than leaving something that looks
# restorable but is not.
cleanup_failed() {
    echo "backup failed; removing incomplete $dest" >&2
    rm -rf "${dest:?}"
}
trap cleanup_failed ERR

echo "==> dumping database '$DB_NAME' from container '$DB_CONTAINER'"
# Custom format: compressed, and pg_restore can restore it selectively.
podman exec "$DB_CONTAINER" \
    pg_dump --username="$DB_USER" --format=custom "$DB_NAME" \
    > "$dest/forgejo-db.dump"

# app.ini holds the secrets Forgejo generated at install time (SECRET_KEY,
# INTERNAL_TOKEN, ...); the database is not usable without them.
echo "==> copying app.ini"
install -m 0600 "$FORGEJO_DIR/data/custom/conf/app.ini" "$dest/app.ini"

trap - ERR

echo "==> backup complete: $dest ($(du -sh "$dest" | cut -f1))"

# Retention. Timestamps sort lexically in chronological order, so plain sort is
# enough. Only whole directories written by a successful run are ever present.
while IFS= read -r stale; do
    [[ -n $stale ]] || continue
    echo "==> pruning old backup: $stale"
    rm -rf "${BACKUP_DIR:?}/${stale:?}"
done < <(
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
        | sort -r \
        | tail -n +$((KEEP + 1))
)
