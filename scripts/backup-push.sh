#!/usr/bin/env bash
# Pousse les archives cold (chiffrées) vers une destination rclone.
# Usage : scripts/backup-push.sh <freebox|kdrive>
#   freebox : push des archives locales vers la Freebox (sans cleanup).
#   kdrive  : push vers kDrive + rétention 72 h.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="backup-push"
. "${_SCRIPTS_DIR}/lib.sh"

DEST="${1:-}"
case "$DEST" in
  freebox)
    REMOTE="$BACKUP_FREEBOX_REMOTE"
    PPATH="$BACKUP_FREEBOX_PATH"
    CLEANUP=0
    ;;
  kdrive)
    REMOTE="$BACKUP_KDRIVE_REMOTE"
    PPATH="$BACKUP_KDRIVE_PATH"
    CLEANUP=1
    ;;
  *)
    die "usage : backup-push.sh <freebox|kdrive>"
    ;;
esac

require_cmd rclone
RCLONE_CONF="${RCLONE_CONF:-/etc/nixlab/rclone.conf}"
[ -f "$RCLONE_CONF" ] || die "rclone.conf absent : $RCLONE_CONF"

# S'assurer que le répertoire source existe (évite un échec silencieux).
mkdir -p "$BACKUP_DIR"

log "push des archives vers $REMOTE:$PPATH …"
rclone --config "$RCLONE_CONF" copy "$BACKUP_DIR" "$REMOTE:$PPATH" \
  --include "vaultwarden-*.tar.age" --transfers 1 --checkers 2 \
  --stats 5s --progress

if [ "$CLEANUP" = 1 ]; then
  log "rétention ${BACKUP_KDRIVE_RETENTION_HOURS}h sur $REMOTE:$PPATH …"
  rclone --config "$RCLONE_CONF" delete "$REMOTE:$PPATH" \
    --include "vaultwarden-*.tar.age" --min-age "${BACKUP_KDRIVE_RETENTION_HOURS}h" \
    --stats 5s
fi

log "push $DEST terminé."